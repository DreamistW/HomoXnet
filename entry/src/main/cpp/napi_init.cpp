#include "napi/native_api.h"
#include "libvpncore.h"
#include "napi_shared.h"
#include "napi_wireguard.h"
#include "napi_runtime_probe.h"
#include "napi_dns_probe.h"
#include "napi_taildrop.h"
#include "http_socket_snapshot.h"
#include <hilog/log.h>

#include <algorithm>
#include <arpa/inet.h>
#include <cerrno>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cctype>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <sys/time.h>
#include <thread>
#include <unistd.h>
#include <vector>

extern "C" int TsnetGetAuthURL(int sd, char *buf, size_t buflen);
extern "C" int TsnetGetStatusJSON(int sd, char *buf, size_t buflen);
extern "C" int TsnetGetPrimaryRoutes(int sd, char *buf, size_t buflen);
extern "C" int TsnetGetExitNodeStatus(int sd, char *buf, size_t buflen);
extern "C" int TsnetEnableMemoryLogs(int sd);
extern "C" int TsnetGetMemoryLogs(int sd, char *buf, size_t buflen);
extern "C" int TsnetGetConnectionTimeline(int sd, char *buf, size_t buflen);
extern "C" int TsnetGetClientIdentity(char *buf, size_t buflen);
extern "C" int TsnetQueryDNSDiagnostics(int sd, char *name, char *buf, size_t buflen);
extern "C" int TsnetRunDNSFixtureProbe(int sd, char *server, char *zone, char *buf, size_t buflen);
extern "C" int TsnetRunSocketCloseProbe(int iterations, char *buf, size_t buflen);
extern "C" int TsnetStartLoginInteractive(int sd);
extern "C" int TsnetLogout(int sd);
extern "C" int TsnetSetTunFD(int sd, int fd, int mtu);
extern "C" int TsnetTailnetMuxOpen(int fd, int mtu);
extern "C" int TsnetTailnetMuxOwned(void);
extern "C" int TsnetTailnetMuxShutdown(void);
extern "C" int TsnetTailnetMuxAttach(int sd, char *profile);
extern "C" int TsnetTailnetMuxDetach(char *profile);
extern "C" int TsnetTailnetMuxSetSelf(int sd, char *profile);
extern "C" int TsnetTailnetMuxCounters(uint64_t *forwarded, uint64_t *dropped,
    uint64_t *readPackets, uint64_t *readErrors, uint64_t *lastReadErrno, uint64_t *tunGeneration);
extern "C" int TsnetTailnetMuxRouteCounters(char *prefix, uint64_t *forwarded,
    uint64_t *paused, uint64_t *unrouted, uint64_t *dropped);
extern "C" int TsnetTailnetMuxEffective(char *profile, char *canonical, char *buf, size_t buflen);
extern "C" int TsnetTailnetEchoListen(int sd, int port);
extern "C" int TsnetTailnetMuxSetRoutes(char *routes, char *choices, char *exitProfile, int exitReady);
extern "C" int TsnetTailnetMuxConflicts(char *buf, size_t buflen);
extern "C" int TsnetSetExitNodeIP(int sd, char *value);
extern "C" int TsnetTailnetMuxSuspendTun();
extern "C" int TsnetTailnetMuxReplaceTun(int fd);
extern "C" int TsnetSetPhysicalInterface(char *value);
extern "C" int TsnetSetProductStatusCallback(int sd, void (*callback)(uint64_t), uint64_t token);

namespace {

std::mutex gProductCallbackMutex;
napi_threadsafe_function gProductCallback = nullptr;
uint64_t gProductCallbackToken = 0;
// 仅网页登录启动注册的 server 可由后续状态读取推进交互登录。
int gInteractiveLoginServer = -1;
bool gInteractiveLoginRequested = false;

void ClearProductCallback(void * = nullptr)
{
    std::lock_guard<std::mutex> lock(gProductCallbackMutex);
    ++gProductCallbackToken;
    if (gProductCallback != nullptr) {
        napi_release_threadsafe_function(gProductCallback, napi_tsfn_abort);
        gProductCallback = nullptr;
    }
}

void NotifyProductStatus(uint64_t token)
{
    std::lock_guard<std::mutex> lock(gProductCallbackMutex);
    if (gProductCallback != nullptr && token == gProductCallbackToken) {
        // 队列容量为 1：ArkTS 忙时合并多次失效通知。
        napi_call_threadsafe_function(gProductCallback, nullptr, napi_tsfn_nonblocking);
    }
}

struct TailnetSnapshot {
    bool started = false;
    bool running = false;
    bool needsLogin = false;
    std::string ips;
    std::string routes;
    std::string exitNodeStatus;
    std::string authUrl;
    std::string error;
    std::string profile;
};

struct StartContext {
    std::string traceId = "0";
    std::chrono::steady_clock::time_point queuedAt = std::chrono::steady_clock::now();
    napi_env env = nullptr;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string stateDir;
    std::string hostname;
    std::string authKey;
    std::string controlUrl;
    std::string exitNodeAddress;
    bool ephemeral = false;
    bool hasAuthKey = false;
    bool allowInteractiveLogin = false;
    bool muxSession = false;
    bool muxAttach = false;
    int timeoutMs = 20000;
    int tunFd = -1;
    int tunMtu = 1280;
    std::string profileId;
    TailnetSnapshot snapshot;
    std::string fatalError;
};

struct StopContext {
    napi_env env = nullptr;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    int result = 0;
};

struct MuxDetachContext {
    napi_env env = nullptr;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string profile;
    std::string error;
    bool setExit = false;
    std::string exitAddress;
};

// fd=-1 表示暂停，正值表示替换；所有调用在 worker 与生命周期锁内执行。
struct MuxTunContext {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    int fd = -1;
    int result = 0;
};

enum class StatusReadKind { Snapshot, MuxSnapshot, Product, MuxProduct, MuxBackend, Dns };

struct StatusReadContext {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    StatusReadKind kind;
    std::string profileId;
    TailnetSnapshot snapshot;
    std::string text;
};

struct DnsContext {
    napi_env env = nullptr;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string name;
    std::string server;
    bool fixture = false;
    std::string diagnostics;
    std::string error;
};

struct PingContext {
    napi_env env = nullptr;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string address;
    std::string profileId;
    std::string result;
    std::string error;
    // 独立 Disco 探测使用一次性错误缓冲，不读会话级 lastError。
    bool disco = false;
    // 入队前在 gTailnetMutex 内绑定的确切 server 句柄。
    // 旧会话关闭后该句柄已从注册表移除，worker 直接用它会安全失败（EBADF），
    // 不会像按 profileId 重查那样误投到同名重挂的新会话。
    int server = -1;
};

std::string FilterTailnetDnsDiagnostics(const std::string &logs)
{
    std::string result;
    size_t offset = 0;
    while (offset < logs.size()) {
        size_t end = logs.find('\n', offset);
        if (end == std::string::npos) {
            end = logs.size();
        }
        const std::string line = logs.substr(offset, end - offset);
        std::string lower = line;
        std::transform(lower.begin(), lower.end(), lower.begin(), [](unsigned char value) {
            return static_cast<char>(std::tolower(value));
        });
        const bool relevant = lower.find("dns") != std::string::npos ||
            lower.find("peerapi") != std::string::npos || lower.find("resolver") != std::string::npos ||
            lower.find("forwarder") != std::string::npos || lower.find("servfail") != std::string::npos ||
            lower.find("doh-dial") != std::string::npos;
        const bool sensitive = lower.find("login.tailscale.com") != std::string::npos ||
            lower.find("prefs{") != std::string::npos || lower.find("persist{") != std::string::npos;
        if (relevant && !sensitive) {
            result += line;
            result += "\n";
            constexpr size_t maxDiagnosticsBytes = 16 * 1024;
            if (result.size() > maxDiagnosticsBytes) {
                const size_t trim = result.find('\n', result.size() - maxDiagnosticsBytes);
                if (trim != std::string::npos) {
                    result.erase(0, trim + 1);
                }
            }
        }
        offset = end + 1;
    }
    return result;
}

bool HasUsableIps(const std::string &ips)
{
    return !ips.empty() && ips.find("invalid IP") == std::string::npos && ips != ",";
}

// mux 的交互授权由状态调用方处理，因此 NeedsLogin 不能依赖 authUrl 非空。
void MarkMuxNeedsLogin(TailnetSnapshot &snapshot, const std::string &backend)
{
    if (!snapshot.running && backend.find("\"BackendState\":\"NeedsLogin\"") != std::string::npos) {
        snapshot.needsLogin = true;
    }
}

TailnetSnapshot ReadSnapshotLocked(int server, const std::string &profile = "")
{
    TailnetSnapshot snapshot;
    snapshot.profile = profile;
    if (server < 0) {
        return snapshot;
    }
    snapshot.started = true;
    snapshot.ips = ReadTsnetString(server, TsnetGetIps);
    snapshot.authUrl = ReadTsnetString(server, TsnetGetAuthURL);
    // 缓存的地址甚至 BackendState=Running 都可能先于首次认证映射出现；
    // 显式的核心标志同时允许零节点场景。
    const std::string backend = ReadTsnetString(server, TsnetGetStatusJSON);
    snapshot.running = HasUsableIps(snapshot.ips) &&
        backend.find("\"OHOSControlMapReady\":true") != std::string::npos &&
        backend.find("\"BackendState\":\"Running\"") != std::string::npos;
    if (snapshot.running) {
        snapshot.routes = ReadTsnetString(server, TsnetGetPrimaryRoutes);
        snapshot.exitNodeStatus = ReadTsnetString(server, TsnetGetExitNodeStatus);
    }
    snapshot.needsLogin = !snapshot.running && !snapshot.authUrl.empty();
    snapshot.error = ReadTsnetError(server);
    return snapshot;
}

napi_value MakeSnapshot(napi_env env, const TailnetSnapshot &snapshot)
{
    napi_value result = nullptr;
    napi_value value = nullptr;
    napi_create_object(env, &result);
    napi_get_boolean(env, snapshot.started, &value);
    napi_set_named_property(env, result, "started", value);
    napi_get_boolean(env, snapshot.running, &value);
    napi_set_named_property(env, result, "running", value);
    napi_get_boolean(env, snapshot.needsLogin, &value);
    napi_set_named_property(env, result, "needsLogin", value);
    napi_set_named_property(env, result, "ips", MakeString(env, snapshot.ips));
    napi_set_named_property(env, result, "routes", MakeString(env, snapshot.routes));
    napi_set_named_property(env, result, "exitNodeStatus", MakeString(env, snapshot.exitNodeStatus));
    napi_set_named_property(env, result, "authUrl", MakeString(env, snapshot.authUrl));
    napi_set_named_property(env, result, "error", MakeString(env, snapshot.error));
    napi_set_named_property(env, result, "profile", MakeString(env, snapshot.profile));
    return result;
}

bool CheckTsnetCall(int server, int result, const char *operation, std::string &error)
{
    if (result == 0) {
        return true;
    }
    error = ReadTsnetError(server);
    if (error.empty()) {
        error = std::string(operation) + " failed with code " + std::to_string(result);
    }
    return false;
}

void ExecuteStart(napi_env, void *data)
{
    auto *context = static_cast<StartContext *>(data);
    const auto trace = [&](const char *stage, int running = -1, int exitReady = -1) {
        const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - context->queuedAt).count();
        OH_LOG_Print(LOG_APP, LOG_INFO, 0, "ConnectionTrace",
            "CONNECT_NATIVE stage=%{public}s|elapsed_ms=%{public}lld|vpn=%{public}d|running=%{public}d|exit_ready=%{public}d|profile=%{public}s|id=%{public}s",
            stage, static_cast<long long>(elapsed), context->tunFd >= 0 ? 1 : 0, running, exitReady,
            context->profileId.c_str(), context->traceId.c_str());
    };
    trace("worker-enter");
    std::lock_guard<std::mutex> lock(gTailnetMutex);
    trace("mutex-acquired");

    const size_t activeProfiles = TailnetMuxProfileCount();
    if (context->muxSession) {
        if (FindTailnetMuxServer(context->profileId) >= 0) {
            context->fatalError = "Tailnet mux profile ID already exists";
            return;
        }
        if (context->muxAttach) {
            if (context->tunFd != -1 || activeProfiles == 0 || TsnetTailnetMuxOwned() != 1) {
                context->fatalError = "Tailnet mux attach requires an active owner and no system TUN fd";
                return;
            }
        } else if (activeProfiles != 0 || context->tunFd < 0) {
            context->fatalError = "Tailnet mux start requires the first profile and a system TUN fd";
            return;
        }
    } else if (activeProfiles != 0) {
        context->fatalError = "Tailnet mux profiles are active";
        return;
    }

    // 附加档案不影响 primary-only 的旧产品状态订阅。
    if (!context->muxAttach) {
        ClearProductCallback();
    }

    // 只有首档案或旧单账号入口可替换旧 server；attach 必须保留所有现有句柄。
    if (!context->muxAttach && gTailnetServer >= 0 && context->tunFd >= 0) {
        TsnetCloseOHOS(gTailnetServer);
        gTailnetServer = -1;
    }

    const int server = TsnetNewServer();
    trace("server-created");
    if (server < 0) {
        context->fatalError = "TsnetNewServer failed";
        return;
    }
    const int previousDefaultServer = gTailnetServer;
    if (!context->muxAttach) {
        gInteractiveLoginServer = -1;
        gInteractiveLoginRequested = false;
        gTailnetServer = server;
    }

    bool muxAttached = false;
    bool muxRegistered = false;
    std::string profileId = context->muxSession ? context->profileId : std::string();
    auto closeServer = [&]() -> bool {
        if (muxAttached) {
            const int detachResult = TsnetTailnetMuxDetach(&profileId[0]);
            if (detachResult != 0) {
                context->fatalError = "Tailnet mux detach failed during start rollback";
                return false;
            }
            muxAttached = false;
        }
        const int closeResult = TsnetCloseOHOS(server);
        if (closeResult != 0) {
            context->fatalError = "Tailnet server close failed during start rollback";
            return false;
        }
        if (muxRegistered) {
            int ignoredServer = -1;
            RemoveTailnetMuxProfile(profileId, ignoredServer);
            muxRegistered = false;
        }
        if (gTailnetServer == server) {
            if (gInteractiveLoginServer == server) {
                gInteractiveLoginServer = -1;
                gInteractiveLoginRequested = false;
            }
            const int replacement = AnyTailnetMuxServer();
            gTailnetServer = replacement >= 0 ? replacement :
                (previousDefaultServer == server ? -1 : previousDefaultServer);
        }
        if (TailnetMuxProfileCount() == 0 && TsnetTailnetMuxOwned() == 1 &&
            TsnetTailnetMuxShutdown() != 0) {
            context->fatalError = "Tailnet mux owner shutdown failed during start rollback";
            return false;
        }
        return true;
    };

    auto fail = [&](int result, const char *operation) {
        if (!CheckTsnetCall(server, result, operation, context->fatalError)) {
            closeServer();
            return true;
        }
        return false;
    };

    if (fail(TsnetEnableMemoryLogs(server), "TsnetEnableMemoryLogs") ||
        fail(TsnetSetDir(server, &context->stateDir[0]), "TsnetSetDir") ||
        fail(TsnetSetHostname(server, &context->hostname[0]), "TsnetSetHostname") ||
        fail(TsnetSetEphemeral(server, context->ephemeral ? 1 : 0), "TsnetSetEphemeral")) {
        return;
    }
    {
        // 登记来源侧车目录；失败不阻断连接，只是收件来源显示为未知。
        char taildropError[512] = {};
        if (TsnetSetTaildropStateDir(server, &context->stateDir[0],
            taildropError, sizeof(taildropError)) != 0) {
            OH_LOG_Print(LOG_APP, LOG_WARN, 0, "TailnetProduct",
                "TAILDROP_STATE|stage=set-dir|result=fail|detail=%{public}s", taildropError);
        }
    }
    if (!context->controlUrl.empty() &&
        fail(TsnetSetControlURL(server, &context->controlUrl[0]), "TsnetSetControlURL")) {
        return;
    }
    if (!context->exitNodeAddress.empty() &&
        fail(TsnetSetExitNodeIP(server, &context->exitNodeAddress[0]), "TsnetSetExitNodeIP")) {
        return;
    }
    if (!context->authKey.empty()) {
        context->hasAuthKey = true;
        const int authResult = TsnetSetAuthKey(server, &context->authKey[0]);
        std::fill(context->authKey.begin(), context->authKey.end(), '\0');
        context->authKey.clear();
        if (fail(authResult, "TsnetSetAuthKey")) {
            return;
        }
    }
    if (context->tunFd >= 0 && !context->muxAttach) {
        // 系统 fd 只交给转发器一次。EBUSY 表示这份 TUN 已经由转发器持有。
        const int opened = TsnetTailnetMuxOpen(context->tunFd, context->tunMtu);
        if (opened != 0 && opened != 16) {
            context->fatalError = "TsnetTailnetMuxOpen failed";
            closeServer();
            return;
        }
    }
    const bool muxOwned = TsnetTailnetMuxOwned() == 1;
    if (context->muxSession && !muxOwned) {
        context->fatalError = "Tailnet mux owner is not available";
        closeServer();
        return;
    }
    if (context->muxSession || muxOwned) {
        // 每个映射到系统 TUN 的 server 都有独立 mux 队列和稳定 ID。
        if (profileId.empty()) {
            profileId = "profile-" + std::to_string(server);
        }
        if (fail(TsnetTailnetMuxAttach(server, &profileId[0]), "TsnetTailnetMuxAttach")) {
            return;
        }
        muxAttached = true;
        if (!RegisterTailnetMuxProfile(profileId, server)) {
            context->fatalError = "Tailnet mux profile ID already exists";
            closeServer();
            return;
        }
        muxRegistered = true;
        if (gTailnetServer < 0) {
            gTailnetServer = server;
        }
    }
    context->profileId = profileId;
    trace("tsnet-start-begin");
    if (fail(TsnetStart(server), "TsnetStart")) {
        trace("tsnet-start-failed");
        return;
    }
    trace("tsnet-start-end");
    // mux 的零超时模式只完成 server 注册，控制面在锁外由账号各自轮询。
    if (context->muxSession && context->timeoutMs == 0) {
        context->snapshot = ReadSnapshotLocked(server, profileId);
        if (context->snapshot.running && !profileId.empty()) {
            TsnetTailnetMuxSetSelf(server, &profileId[0]);
        }
        context->snapshot.profile = context->profileId;
        trace("mux-registered", context->snapshot.running);
        return;
    }
    gInteractiveLoginServer = context->allowInteractiveLogin && !context->hasAuthKey ? server : -1;
    gInteractiveLoginRequested = gInteractiveLoginServer >= 0;

    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(context->timeoutMs);
    bool interactiveLoginStarted = false;
    int polls = 0;
    int previousRunning = -1;
    int previousExitReady = -1;
    size_t timelineOffset = 0;
    do {
        context->snapshot = ReadSnapshotLocked(server, profileId);
        const std::string timeline = ReadTsnetString(server, TsnetGetConnectionTimeline);
        while (timelineOffset < timeline.size()) {
            const size_t end = timeline.find('\n', timelineOffset);
            if (end == std::string::npos) { break; }
            const std::string event = timeline.substr(timelineOffset, end - timelineOffset);
            timelineOffset = end + 1;
            OH_LOG_Print(LOG_APP, LOG_INFO, 0, "ConnectionTrace", "CONNECT_CONTROL %{public}s|id=%{public}s", event.c_str(), context->traceId.c_str());
        }
        if (!profileId.empty() && context->snapshot.running) {
            TsnetTailnetMuxSetSelf(server, &profileId[0]);
        }
        const bool exitNodeReady = context->exitNodeAddress.empty() ||
            (context->snapshot.exitNodeStatus.find("online=true|ips=") == 0 &&
             context->snapshot.exitNodeStatus.find(context->exitNodeAddress) != std::string::npos);
        if (polls++ % 20 == 0 || previousRunning != context->snapshot.running || previousExitReady != exitNodeReady) {
            trace("control-state", context->snapshot.running, exitNodeReady);
            // BackendState 可能来自缓存状态；产品意义上的 running 还需要
            // 活控制面映射。日志只记录数值/布尔事实。
            const std::string backend = ReadTsnetString(server, TsnetGetStatusJSON);
            const std::string product = ReadTsnetString(server, TsnetGetProductStatusJSON);
            int peerCount = 0;
            size_t pos = 0;
            while ((pos = product.find("\"online\":", pos)) != std::string::npos) {
                ++peerCount;
                pos += 9;
            }
            OH_LOG_Print(LOG_APP, LOG_INFO, 0, "ConnectionTrace",
                "CONNECT_NATIVE stage=control-details|backend_running=%{public}d|peers=%{public}d|exit_present=%{public}d|id=%{public}s",
                backend.find("\"BackendState\":\"Running\"") != std::string::npos ? 1 : 0,
                peerCount, context->snapshot.exitNodeStatus.empty() ? 0 : 1, context->traceId.c_str());
            previousRunning = context->snapshot.running;
            previousExitReady = exitNodeReady;
        }
        if ((context->snapshot.running && exitNodeReady) || context->snapshot.needsLogin) {
            context->snapshot.profile = context->profileId;
            trace(context->snapshot.needsLogin ? "needs-login" : "ready", context->snapshot.running, exitNodeReady);
            return;
        }
        if (context->allowInteractiveLogin && !context->hasAuthKey && !interactiveLoginStarted) {
            const std::string debugStatus = ReadTsnetString(server, TsnetGetStatusJSON);
            if (debugStatus.find("\"BackendState\":\"NeedsLogin\"") != std::string::npos) {
                gInteractiveLoginRequested = false;
                if (TsnetStartLoginInteractive(server) == 0) {
                    interactiveLoginStarted = true;
                }
            }
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(250));
    } while (std::chrono::steady_clock::now() < deadline);

    context->snapshot = ReadSnapshotLocked(server, profileId);
    context->snapshot.profile = context->profileId;
    trace("wait-deadline", context->snapshot.running, previousExitReady);
    if (!context->snapshot.running && !context->snapshot.needsLogin && context->snapshot.error.empty()) {
        const std::string debugStatus = RedactAuthUrls(ReadTsnetString(server, TsnetGetStatusJSON));
        std::string debugLogs = RedactAuthUrls(ReadTsnetString(server, TsnetGetMemoryLogs));
        if (debugLogs.size() > 1200) {
            debugLogs = debugLogs.substr(debugLogs.size() - 1200);
        }
        context->snapshot.error = "Timed out waiting for Tailnet state";
        if (!debugStatus.empty()) {
            context->snapshot.error += ": " + debugStatus;
        }
        if (!debugLogs.empty()) {
            context->snapshot.error += " logs=" + debugLogs;
        }
    }
    if (!context->snapshot.running && !context->snapshot.needsLogin && !context->allowInteractiveLogin) {
        const std::string startError = context->snapshot.error;
        if (closeServer()) {
            context->snapshot.started = false;
        } else if (context->snapshot.error.empty()) {
            context->snapshot.error = startError.empty() ? "Tailnet did not reach running state" : startError;
        }
    }
}

void CompleteStart(napi_env env, napi_status status, void *data)
{
    auto *context = static_cast<StartContext *>(data);
    if (status != napi_ok) {
        Reject(env, context->deferred, "Tailnet start worker failed");
    } else if (!context->fatalError.empty()) {
        Reject(env, context->deferred, context->fatalError);
    } else {
        napi_resolve_deferred(env, context->deferred, MakeSnapshot(env, context->snapshot));
    }
    napi_delete_async_work(env, context->work);
    std::fill(context->authKey.begin(), context->authKey.end(), '\0');
    context->authKey.clear();
    delete context;
}

static napi_value QueueStartContext(napi_env env, StartContext *context, const char *resourceName)
{
    const auto destroy = [&]() {
        std::fill(context->authKey.begin(), context->authKey.end(), '\0');
        context->authKey.clear();
        delete context;
    };
    napi_value promise = nullptr;
    if (napi_create_promise(env, &context->deferred, &promise) != napi_ok) {
        destroy();
        napi_throw_error(env, nullptr, "Tailnet start promise creation failed");
        return nullptr;
    }
    napi_value resource = MakeString(env, resourceName);
    if (resource == nullptr || napi_create_async_work(env, nullptr, resource, ExecuteStart,
        CompleteStart, context, &context->work) != napi_ok) {
        Reject(env, context->deferred, "Tailnet start worker creation failed");
        destroy();
        return promise;
    }
    if (napi_queue_async_work(env, context->work) != napi_ok) {
        napi_delete_async_work(env, context->work);
        context->work = nullptr;
        Reject(env, context->deferred, "Tailnet start worker queue failed");
        destroy();
    }
    return promise;
}

void ExecuteStop(napi_env, void *data)
{
    auto *context = static_cast<StopContext *>(data);
    std::lock_guard<std::mutex> lock(gTailnetMutex);
    ClearProductCallback();
    const std::vector<TailnetMuxSession> profiles = SnapshotTailnetMuxProfiles();
    const int previousDefault = gTailnetServer;
    bool defaultWasTracked = false;
    for (const TailnetMuxSession &profile : profiles) {
        defaultWasTracked = defaultWasTracked || profile.server == previousDefault;
    }
    // 停止前取消全部进行中的 Taildrop，避免 Go 侧等待 30 分钟超时。
    for (const TailnetMuxSession &profile : profiles) {
        CancelTaildropTransfersForProfile(profile.profileId);
    }
    const int shutdownResult = TsnetTailnetMuxShutdown();
    if (context->result == 0 && shutdownResult != 0) {
        context->result = shutdownResult;
    }
    for (const TailnetMuxSession &profile : profiles) {
        const int closeResult = TsnetCloseOHOS(profile.server);
        if (context->result == 0 && closeResult != 0) {
            context->result = closeResult;
        }
        if (closeResult == 0) {
            int ignoredServer = -1;
            RemoveTailnetMuxProfile(profile.profileId, ignoredServer);
        }
    }
    if (previousDefault >= 0 && !defaultWasTracked) {
        const int closeResult = TsnetCloseOHOS(previousDefault);
        if (context->result == 0 && closeResult != 0) {
            context->result = closeResult;
        }
        if (closeResult == 0) {
            gTailnetServer = -1;
            gInteractiveLoginServer = -1;
            gInteractiveLoginRequested = false;
        }
    }
    if (defaultWasTracked) {
        gTailnetServer = AnyTailnetMuxServer();
    }
}

void CompleteStop(napi_env env, napi_status status, void *data)
{
    auto *context = static_cast<StopContext *>(data);
    if (status != napi_ok || context->result != 0) {
        Reject(env, context->deferred, "Failed to stop Tailnet server");
    } else {
        napi_value result = nullptr;
        napi_get_boolean(env, true, &result);
        napi_resolve_deferred(env, context->deferred, result);
    }
    if (context->work != nullptr) {
        napi_delete_async_work(env, context->work);
    }
    delete context;
}

static napi_value QueueStopContext(napi_env env, StopContext *context)
{
    napi_value promise = nullptr;
    if (napi_create_promise(env, &context->deferred, &promise) != napi_ok) {
        ExecuteStop(env, context);
        delete context;
        napi_throw_error(env, nullptr, "Tailnet stop promise creation failed");
        return nullptr;
    }
    napi_value resource = MakeString(env, "tailnetStop");
    if (resource == nullptr || napi_create_async_work(env, nullptr, resource,
        ExecuteStop, CompleteStop, context, &context->work) != napi_ok) {
        ExecuteStop(env, context);
        CompleteStop(env, napi_ok, context);
        return promise;
    }
    if (napi_queue_async_work(env, context->work) != napi_ok) {
        napi_delete_async_work(env, context->work);
        context->work = nullptr;
        ExecuteStop(env, context);
        CompleteStop(env, napi_ok, context);
    }
    return promise;
}

void ExecuteLogout(napi_env, void *data)
{
    auto *context = static_cast<StopContext *>(data);
    std::lock_guard<std::mutex> lock(gTailnetMutex);
    context->result = gTailnetServer >= 0 ? TsnetLogout(gTailnetServer) : EBADF;
}

void CompleteLogout(napi_env env, napi_status status, void *data)
{
    auto *context = static_cast<StopContext *>(data);
    if (status != napi_ok || context->result != 0) {
        Reject(env, context->deferred, "Failed to log out Tailnet node");
    } else {
        napi_value result = nullptr;
        napi_get_boolean(env, true, &result);
        napi_resolve_deferred(env, context->deferred, result);
    }
    napi_delete_async_work(env, context->work);
    delete context;
}

void ExecuteTailnetPing(napi_env, void *data)
{
    auto *context = static_cast<PingContext *>(data);
    if (context->disco) {
        // Disco 探测单轮最长 3s，等待期间不能持有生命周期互斥，否则会阻塞
        // 断开/重开与其它档案的生命周期操作；句柄已在入队时绑定。
        if (context->server < 0) {
            context->error = "Tailnet server is not started";
            return;
        }
        char buffer[4096] = {0};
        // 一次性错误缓冲：不与会话级 lastError 或其它并发调用竞争，也不泄漏节点端点。
        char errorBuffer[512] = {0};
        if (TsnetPingPath(context->server, &context->address[0], buffer, sizeof(buffer),
            errorBuffer, sizeof(errorBuffer)) != 0) {
            context->error = errorBuffer[0] == '\0' ? "Tailnet ping failed" : std::string(errorBuffer);
            return;
        }
        context->result = buffer;
        return;
    }
    std::lock_guard<std::mutex> lock(gTailnetMutex);
    const int server = context->profileId.empty() ? gTailnetServer : FindTailnetMuxServer(context->profileId);
    if (server < 0) {
        context->error = context->profileId.empty() ? "Tailnet server is not started" : "Tailnet profile is not started";
        return;
    }
    char buffer[4096] = {0};
    if (TsnetPing(server, &context->address[0], buffer, sizeof(buffer)) != 0) {
        context->error = ReadTsnetError(server);
        if (context->error.empty()) {
            context->error = "Tailnet ping failed";
        }
        return;
    }
    context->result = buffer;
}

void CompleteTailnetPing(napi_env env, napi_status status, void *data)
{
    auto *context = static_cast<PingContext *>(data);
    if (status != napi_ok) {
        Reject(env, context->deferred, "Tailnet ping worker failed");
    } else if (!context->error.empty()) {
        Reject(env, context->deferred, context->error);
    } else {
        napi_resolve_deferred(env, context->deferred, MakeString(env, context->result));
    }
    napi_delete_async_work(env, context->work);
    delete context;
}

void ExecuteDnsDiagnostics(napi_env, void *data)
{
    auto *context = static_cast<DnsContext *>(data);
    std::lock_guard<std::mutex> lock(gTailnetMutex);
    if (gTailnetServer < 0) {
        context->error = "Tailnet is not started";
        return;
    }
    char buffer[4096] = {0};
    const int result = context->fixture
        ? TsnetRunDNSFixtureProbe(gTailnetServer, &context->server[0], &context->name[0], buffer, sizeof(buffer))
        : TsnetQueryDNSDiagnostics(gTailnetServer, &context->name[0], buffer, sizeof(buffer));
    if (result != 0) {
        context->error = ReadTsnetError(gTailnetServer);
        if (context->error.empty()) {
            context->error = "TsnetQueryDNSDiagnostics failed";
        }
        return;
    }
    context->diagnostics = buffer;
}

void CompleteDnsDiagnostics(napi_env env, napi_status status, void *data)
{
    auto *context = static_cast<DnsContext *>(data);
    if (status != napi_ok) {
        Reject(env, context->deferred, "Tailnet DNS diagnostics worker failed");
    } else if (!context->error.empty()) {
        Reject(env, context->deferred, context->error);
    } else {
        napi_resolve_deferred(env, context->deferred, MakeString(env, context->diagnostics));
    }
    napi_delete_async_work(env, context->work);
    delete context;
}

} // namespace

// 在工作线程运行 Taildrop，避免传输阻塞 Extension 的路由与停止操作。
static napi_value TailnetTaildrop(napi_env env, napi_callback_info info)
{
    struct Work {
        napi_async_work work = nullptr;
        napi_deferred deferred = nullptr;
        int server = -1;
        int32_t fd = -1;
        int64_t size = 0;
        int result = 0;
        std::string target;
        std::string name;
        std::string output;
    };
    size_t argc = 4;
    napi_value args[4] = {};
    auto *job = new Work;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 4 ||
        !ReadString(env, args[0], job->target) || !ReadString(env, args[1], job->name) ||
        napi_get_value_int32(env, args[2], &job->fd) != napi_ok ||
        napi_get_value_int64(env, args[3], &job->size) != napi_ok) {
        delete job;
        napi_throw_type_error(env, nullptr, "invalid Taildrop arguments");
        return nullptr;
    }
    {
        std::lock_guard<std::mutex> lock(gTailnetMutex);
        job->server = gTailnetServer;
    }
    napi_value promise = nullptr;
    napi_create_promise(env, &job->deferred, &promise);
    napi_status status = napi_create_async_work(env, nullptr, MakeString(env, "Taildrop"),
        [](napi_env, void *data) {
            auto *task = static_cast<Work *>(data);
            if (task->fd < 0) {
                std::vector<char> buffer(256 * 1024, '\0');
                task->result = TsnetTaildropList(task->server, task->target == "inbox", buffer.data(), buffer.size());
                if (task->result == 0) {
                    task->output = buffer.data();
                }
            } else {
                task->result = TsnetTaildropTransfer(task->server, &task->target[0], &task->name[0], task->fd, task->size);
            }
        }, [](napi_env env, napi_status status, void *data) {
            auto *task = static_cast<Work *>(data);
            if (status == napi_ok && task->result == 0) {
                napi_resolve_deferred(env, task->deferred, MakeString(env, task->output));
            } else {
                Reject(env, task->deferred, "Taildrop failed: " + std::to_string(task->result));
            }
            napi_delete_async_work(env, task->work);
            delete task;
        }, job, &job->work);
    if (status != napi_ok || napi_queue_async_work(env, job->work) != napi_ok) {
        Reject(env, job->deferred, "could not queue Taildrop operation");
        if (job->work != nullptr) { napi_delete_async_work(env, job->work); }
        delete job;
    }
    return promise;
}

static napi_value Add(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
        napi_throw_type_error(env, nullptr, "add expects two integer arguments");
        return nullptr;
    }
    int64_t a = 0;
    int64_t b = 0;
    if (napi_get_value_int64(env, args[0], &a) != napi_ok || napi_get_value_int64(env, args[1], &b) != napi_ok) {
        napi_throw_type_error(env, nullptr, "add expects two integer arguments");
        return nullptr;
    }
    napi_value result = nullptr;
    napi_create_int64(env, static_cast<int64_t>(GoAdd(a, b)), &result);
    return result;
}

static napi_value ProbeLibTailscale(napi_env env, napi_callback_info info)
{
    (void)info;
    const int server = TsnetNewServer();
    const int closeResult = TsnetCloseOHOS(server);
    napi_value result = nullptr;
    napi_create_int32(env, closeResult == 0 ? server : -1, &result);
    return result;
}

static napi_value TailnetClientIdentity(napi_env env, napi_callback_info info)
{
    (void)info;
    std::vector<char> buffer(1024, '\0');
    if (TsnetGetClientIdentity(buffer.data(), buffer.size()) != 0) {
        return MakeString(env, std::string());
    }
    return MakeString(env, std::string(buffer.data()));
}

static bool GetSingleInt32Argument(napi_env env, napi_callback_info info, int32_t *value)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1 ||
        napi_get_value_int32(env, args[0], value) != napi_ok) {
        napi_throw_type_error(env, nullptr, "expected one integer file descriptor");
        return false;
    }
    return true;
}

static napi_value ProbeFd(napi_env env, napi_callback_info info)
{
    int32_t fd = -1;
    if (!GetSingleInt32Argument(env, info, &fd)) {
        return nullptr;
    }
    napi_value result = nullptr;
    napi_create_int64(env, GoProbeFd(fd), &result);
    return result;
}

static napi_value TunLoopback(napi_env env, napi_callback_info info)
{
    int32_t fd = -1;
    if (!GetSingleInt32Argument(env, info, &fd)) {
        return nullptr;
    }
    napi_value result = nullptr;
    napi_create_int64(env, GoTunLoopback(fd), &result);
    return result;
}

static napi_value TailnetStart(napi_env env, napi_callback_info info)
{
    size_t argc = 8;
    napi_value args[8] = {};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || (argc != 7 && argc != 8)) {
        napi_throw_type_error(env, nullptr,
            "tailnetStart expects stateDir, hostname, authKey, controlUrl, ephemeral timeoutMs and traceId");
        return nullptr;
    }
    auto *context = new StartContext();
    context->env = env;
    if (!ReadString(env, args[6], context->traceId) || context->traceId.empty() ||
        context->traceId.size() > 40 || context->traceId.find_first_not_of("0123456789-") != std::string::npos) {
        delete context;
        napi_throw_type_error(env, nullptr, "invalid connection trace ID");
        return nullptr;
    }
    int32_t timeoutMs = 0;
    if (!ReadString(env, args[0], context->stateDir) || !ReadString(env, args[1], context->hostname) ||
        !ReadString(env, args[2], context->authKey) || !ReadString(env, args[3], context->controlUrl) ||
        napi_get_value_bool(env, args[4], &context->ephemeral) != napi_ok ||
        napi_get_value_int32(env, args[5], &timeoutMs) != napi_ok || context->stateDir.empty() ||
        context->hostname.empty()) {
        std::fill(context->authKey.begin(), context->authKey.end(), '\0');
        context->authKey.clear();
        delete context;
        napi_throw_type_error(env, nullptr, "invalid tailnetStart arguments");
        return nullptr;
    }
    context->timeoutMs = std::max(1000, std::min(static_cast<int>(timeoutMs), 60000));
    if (argc == 8 && napi_get_value_bool(env, args[7], &context->allowInteractiveLogin) != napi_ok) {
        std::fill(context->authKey.begin(), context->authKey.end(), '\0');
        delete context;
        napi_throw_type_error(env, nullptr, "invalid interactive login flag");
        return nullptr;
    }
    return QueueStartContext(env, context, "tailnetStart");
}

static napi_value TailnetMuxCounters(napi_env env, napi_callback_info)
{
    uint64_t forwarded = 0;
    uint64_t dropped = 0;
    uint64_t readPackets = 0;
    uint64_t readErrors = 0;
    uint64_t lastReadErrno = 0;
    uint64_t tunGeneration = 0;
    TsnetTailnetMuxCounters(&forwarded, &dropped, &readPackets, &readErrors, &lastReadErrno, &tunGeneration);
    const std::string counters =
        "forwarded=" + std::to_string(forwarded) + "|dropped=" + std::to_string(dropped) +
        "|readPackets=" + std::to_string(readPackets) +
        "|readErrors=" + std::to_string(readErrors) +
        "|lastReadErrno=" + std::to_string(lastReadErrno) +
        "|tunGeneration=" + std::to_string(tunGeneration);
    return MakeString(env, counters.c_str());
}

static napi_value TailnetMuxRouteCounters(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
        napi_throw_type_error(env, nullptr, "tailnetMuxRouteCounters expects a prefix");
        return nullptr;
    }
    std::string prefix;
    if (!ReadString(env, args[0], prefix) || prefix.empty()) {
        napi_throw_type_error(env, nullptr, "invalid tailnetMuxRouteCounters prefix");
        return nullptr;
    }
    uint64_t forwarded = 0;
    uint64_t paused = 0;
    uint64_t unrouted = 0;
    uint64_t dropped = 0;
    const int result = TsnetTailnetMuxRouteCounters(&prefix[0], &forwarded, &paused, &unrouted, &dropped);
    if (result != 0) {
        napi_throw_error(env, nullptr, "failed to read mux route counters");
        return nullptr;
    }
    const std::string counters =
        "forwarded=" + std::to_string(forwarded) + "|paused=" + std::to_string(paused) +
        "|unrouted=" + std::to_string(unrouted) + "|dropped=" + std::to_string(dropped);
    return MakeString(env, counters.c_str());
}

void ExecuteMuxDetach(napi_env, void *data)
{
    auto *context = static_cast<MuxDetachContext *>(data);
    std::lock_guard<std::mutex> lock(gTailnetMutex);
    const int server = FindTailnetMuxServer(context->profile);
    if (server < 0) {
        context->error = "Tailnet mux profile is not attached";
        return;
    }
    // LocalAPI 修改可能等待网络状态，始终放在 worker 中且只操作指定账号。
    if (context->setExit) {
        // 项目使用 C++14，string::data 返回 const 指针；C ABI 需要可写 NUL 缓冲。
        std::string address = context->exitAddress;
        address.push_back('\0');
        if (TsnetSetExitNodeIP(server, &address[0]) != 0) {
            context->error = "Failed to update tailnet exit node";
        }
        return;
    }
    // 先取消该档案进行中的传输，避免关闭 server 时仍有 TLS 写入。
    CancelTaildropTransfersForProfile(context->profile);
    // 先关闭该档案的队列，再关闭对应 server；其他 profile 的句柄保持不变。
    const int detachResult = TsnetTailnetMuxDetach(&context->profile[0]);
    if (detachResult != 0) {
        context->error = ReadTsnetError(server);
        if (context->error.empty()) {
            context->error = "mux detach failed";
        }
        return;
    }
    const int closeResult = TsnetCloseOHOS(server);
    if (closeResult != 0) {
        context->error = "mux server close failed";
        return;
    }
    int removedServer = -1;
    if (!RemoveTailnetMuxProfile(context->profile, removedServer) || removedServer != server) {
        context->error = "mux profile registry changed during detach";
        return;
    }
    if (gTailnetServer == server) {
        ClearProductCallback();
        gTailnetServer = AnyTailnetMuxServer();
    }
    if (TailnetMuxProfileCount() == 0 && TsnetTailnetMuxOwned() == 1 &&
        TsnetTailnetMuxShutdown() != 0) {
        context->error = "mux owner shutdown failed";
    }
}

void CompleteMuxDetach(napi_env env, napi_status status, void *data)
{
    auto *context = static_cast<MuxDetachContext *>(data);
    if (status != napi_ok || !context->error.empty()) {
        Reject(env, context->deferred, context->error.empty() ? "Failed to detach mux profile" : context->error);
    } else {
        napi_value result = nullptr;
        napi_get_boolean(env, true, &result);
        napi_resolve_deferred(env, context->deferred, result);
    }
    napi_delete_async_work(env, context->work);
    delete context;
}

static napi_value QueueMuxAction(napi_env env, napi_callback_info info, bool setExit)
{
    size_t argc = 2;
    napi_value args[2] = {};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != (setExit ? 2U : 1U)) {
        napi_throw_type_error(env, nullptr, "tailnetMuxDetach expects a profile name");
        return nullptr;
    }
    auto *context = new MuxDetachContext();
    context->env = env;
    context->setExit = setExit;
    if (!ReadString(env, args[0], context->profile) || !IsValidTailnetMuxProfileId(context->profile)) {
        delete context;
        napi_throw_type_error(env, nullptr, "invalid tailnetMuxDetach profile");
        return nullptr;
    }
    if (setExit) {
        in6_addr address6 = {};
        in_addr address4 = {};
        if (!ReadString(env, args[1], context->exitAddress) || (!context->exitAddress.empty() &&
            inet_pton(AF_INET, context->exitAddress.c_str(), &address4) != 1 &&
            inet_pton(AF_INET6, context->exitAddress.c_str(), &address6) != 1)) {
            delete context;
            napi_throw_type_error(env, nullptr, "invalid exit address");
            return nullptr;
        }
    }
    napi_value promise = nullptr;
    if (napi_create_promise(env, &context->deferred, &promise) != napi_ok) {
        delete context;
        napi_throw_error(env, nullptr, "Tailnet mux detach promise creation failed");
        return nullptr;
    }
    napi_value resourceName = MakeString(env, "tailnetMuxDetach");
    if (resourceName == nullptr || napi_create_async_work(env, nullptr, resourceName,
        ExecuteMuxDetach, CompleteMuxDetach, context, &context->work) != napi_ok) {
        Reject(env, context->deferred, "Tailnet mux detach worker creation failed");
        delete context;
        return promise;
    }
    if (napi_queue_async_work(env, context->work) != napi_ok) {
        napi_delete_async_work(env, context->work);
        Reject(env, context->deferred, "Tailnet mux detach worker queue failed");
        delete context;
    }
    return promise;
}

static napi_value TailnetMuxDetach(napi_env env, napi_callback_info info)
{
    return QueueMuxAction(env, info, false);
}

static napi_value TailnetMuxSetExit(napi_env env, napi_callback_info info)
{
    return QueueMuxAction(env, info, true);
}

static void ExecuteMuxTun(napi_env, void *data)
{
    auto *context = static_cast<MuxTunContext *>(data);
    std::lock_guard<std::mutex> lock(gTailnetMutex);
    context->result = context->fd < 0 ? TsnetTailnetMuxSuspendTun() : TsnetTailnetMuxReplaceTun(context->fd);
}

static void CompleteMuxTun(napi_env env, napi_status status, void *data)
{
    auto *context = static_cast<MuxTunContext *>(data);
    if (status != napi_ok || context->result != 0) {
        Reject(env, context->deferred, "Tailnet system TUN update failed");
    } else {
        napi_value result = nullptr;
        napi_get_boolean(env, true, &result);
        napi_resolve_deferred(env, context->deferred, result);
    }
    napi_delete_async_work(env, context->work);
    delete context;
}

static napi_value TailnetMuxUpdateTun(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {};
    auto *context = new MuxTunContext();
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1 ||
        napi_get_value_int32(env, args[0], &context->fd) != napi_ok || context->fd == 0 || context->fd < -1) {
        delete context;
        napi_throw_type_error(env, nullptr, "expected -1 or a valid TUN fd");
        return nullptr;
    }
    napi_value promise = nullptr;
    if (napi_create_promise(env, &context->deferred, &promise) != napi_ok) {
        delete context;
        napi_throw_error(env, nullptr, "TUN update promise creation failed");
        return nullptr;
    }
    napi_value name = MakeString(env, "tailnetMuxUpdateTun");
    if (name == nullptr || napi_create_async_work(env, nullptr, name, ExecuteMuxTun, CompleteMuxTun,
        context, &context->work) != napi_ok) {
        Reject(env, context->deferred, "TUN update worker creation failed");
        delete context;
        return promise;
    }
    if (napi_queue_async_work(env, context->work) != napi_ok) {
        Reject(env, context->deferred, "TUN update worker queue failed");
        napi_delete_async_work(env, context->work);
        delete context;
    }
    return promise;
}

static napi_value TailnetMuxEffective(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
        napi_throw_type_error(env, nullptr, "tailnetMuxEffective expects profile and canonical");
        return nullptr;
    }
    std::string profile;
    std::string canonical;
    if (!ReadString(env, args[0], profile) || !ReadString(env, args[1], canonical) ||
        !IsValidTailnetMuxProfileId(profile) || canonical.empty()) {
        napi_throw_type_error(env, nullptr, "invalid tailnetMuxEffective arguments");
        return nullptr;
    }
    char buffer[64] = {};
    const int result = TsnetTailnetMuxEffective(&profile[0], &canonical[0], buffer, sizeof(buffer));
    if (result != 0) {
        return MakeString(env, "");
    }
    return MakeString(env, std::string(buffer));
}

// 按 profileId 选择 echo listener 所属的 server，不依赖主档案或附加槽位。
static napi_value TailnetMuxEchoListen(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {};
    std::string profileId;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1 ||
        !ReadString(env, args[0], profileId) || !IsValidTailnetMuxProfileId(profileId)) {
        napi_throw_type_error(env, nullptr, "tailnetMuxEchoListen expects a valid profileId");
        return nullptr;
    }
    std::lock_guard<std::mutex> lock(gTailnetMutex);
    const int server = FindTailnetMuxServer(profileId);
    if (server < 0) {
        return MakeString(env, "result=no-profile");
    }
    const int result = TsnetTailnetEchoListen(server, 18084);
    return MakeString(env, result == 0 ? "result=ok" : "result=fail");
}

static napi_value TailnetMuxSetRoutes(napi_env env, napi_callback_info info)
{
    size_t argc = 4;
    napi_value args[4] = {};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 4) {
        napi_throw_type_error(env, nullptr, "tailnetMuxSetRoutes expects routes, choices, exit and exitReady");
        return nullptr;
    }
    std::string routes;
    std::string choices;
    std::string exitProfile;
    bool exitReady = false;
    if (!ReadString(env, args[0], routes) || !ReadString(env, args[1], choices) ||
        !ReadString(env, args[2], exitProfile) ||
        napi_get_value_bool(env, args[3], &exitReady) != napi_ok) {
        napi_throw_type_error(env, nullptr, "invalid tailnetMuxSetRoutes arguments");
        return nullptr;
    }
    const int result = TsnetTailnetMuxSetRoutes(&routes[0], &choices[0], &exitProfile[0], exitReady ? 1 : 0);
    if (result == 16) {
        napi_throw_error(env, nullptr, "mux route conflict");
        return nullptr;
    }
    return MakeString(env, result == 0 ? "ok" : "error");
}

static napi_value TailnetMuxConflicts(napi_env env, napi_callback_info info)
{
    (void)info;
    char buffer[512] = {};
    TsnetTailnetMuxConflicts(buffer, sizeof(buffer));
    return MakeString(env, std::string(buffer));
}

static napi_value TailnetMuxAttach(napi_env env, napi_callback_info info)
{
    size_t argc = 6;
    napi_value args[6] = {};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 6) {
        napi_throw_type_error(env, nullptr,
            "tailnetMuxAttach expects profileId, stateDir, hostname, authKey, timeoutMs and traceId");
        return nullptr;
    }
    auto *context = new StartContext();
    context->env = env;
    context->muxSession = true;
    context->muxAttach = true;
    int32_t timeoutMs = 0;
    if (!ReadString(env, args[0], context->profileId) ||
        !IsValidTailnetMuxProfileId(context->profileId) ||
        !ReadString(env, args[5], context->traceId) || context->traceId.empty() ||
        !ReadString(env, args[1], context->stateDir) || !ReadString(env, args[2], context->hostname) ||
        !ReadString(env, args[3], context->authKey) ||
        napi_get_value_int32(env, args[4], &timeoutMs) != napi_ok ||
        (!context->authKey.empty() && context->authKey.rfind("tskey-auth-", 0) != 0) || context->stateDir.empty() || context->hostname.empty()) {
        std::fill(context->authKey.begin(), context->authKey.end(), '\0');
        delete context;
        napi_throw_type_error(env, nullptr, "invalid tailnetMuxAttach arguments");
        return nullptr;
    }
    if (timeoutMs < 0 || timeoutMs > 60000) {
        std::fill(context->authKey.begin(), context->authKey.end(), '\0');
        delete context;
        napi_throw_type_error(env, nullptr, "invalid tailnetMuxAttach timeout");
        return nullptr;
    }
    context->timeoutMs = timeoutMs == 0 ? 0 : std::max(1000, std::min(static_cast<int>(timeoutMs), 60000));
    return QueueStartContext(env, context, "tailnetMuxAttach");
}

static napi_value TailnetMuxStart(napi_env env, napi_callback_info info)
{
    size_t argc = 8;
    napi_value args[8] = {};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 8) {
        napi_throw_type_error(env, nullptr,
            "tailnetMuxStart expects profileId, stateDir, hostname, authKey, tunFd, tunMtu, timeoutMs and traceId");
        return nullptr;
    }
    auto *context = new StartContext();
    context->env = env;
    context->muxSession = true;
    int32_t tunFd = -1;
    int32_t tunMtu = 0;
    int32_t timeoutMs = 0;
    if (!ReadString(env, args[0], context->profileId) ||
        !IsValidTailnetMuxProfileId(context->profileId) ||
        !ReadString(env, args[7], context->traceId) || context->traceId.empty() ||
        !ReadString(env, args[1], context->stateDir) || !ReadString(env, args[2], context->hostname) ||
        !ReadString(env, args[3], context->authKey) ||
        napi_get_value_int32(env, args[4], &tunFd) != napi_ok ||
        napi_get_value_int32(env, args[5], &tunMtu) != napi_ok ||
        napi_get_value_int32(env, args[6], &timeoutMs) != napi_ok ||
        (!context->authKey.empty() && context->authKey.rfind("tskey-auth-", 0) != 0) || context->stateDir.empty() || context->hostname.empty() || tunFd < 0 || tunMtu < 576 || tunMtu > 1500) {
        std::fill(context->authKey.begin(), context->authKey.end(), '\0');
        delete context;
        napi_throw_type_error(env, nullptr, "invalid tailnetMuxStart arguments");
        return nullptr;
    }
    context->tunFd = tunFd;
    context->tunMtu = tunMtu;
    if (timeoutMs < 0 || timeoutMs > 60000) {
        std::fill(context->authKey.begin(), context->authKey.end(), '\0');
        delete context;
        napi_throw_type_error(env, nullptr, "invalid tailnetMuxStart timeout");
        return nullptr;
    }
    context->timeoutMs = timeoutMs == 0 ? 0 : std::max(1000, std::min(static_cast<int>(timeoutMs), 60000));
    return QueueStartContext(env, context, "tailnetMuxStart");
}

static napi_value TailnetVpnStart(napi_env env, napi_callback_info info)
{
    size_t argc = 8;
    napi_value args[8] = {};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 8) {
        napi_throw_type_error(env, nullptr,
            "tailnetVpnStart expects stateDir, hostname, controlUrl, exitNodeAddress, tunFd, tunMtu timeoutMs and traceId");
        return nullptr;
    }
    auto *context = new StartContext();
    context->env = env;
    if (!ReadString(env, args[7], context->traceId) || context->traceId.empty() ||
        context->traceId.size() > 40 || context->traceId.find_first_not_of("0123456789-") != std::string::npos) {
        delete context;
        napi_throw_type_error(env, nullptr, "invalid connection trace ID");
        return nullptr;
    }
    int32_t tunFd = -1;
    int32_t tunMtu = 0;
    int32_t timeoutMs = 0;
    if (!ReadString(env, args[0], context->stateDir) || !ReadString(env, args[1], context->hostname) ||
        !ReadString(env, args[2], context->controlUrl) || !ReadString(env, args[3], context->exitNodeAddress) ||
        napi_get_value_int32(env, args[4], &tunFd) != napi_ok ||
        napi_get_value_int32(env, args[5], &tunMtu) != napi_ok ||
        napi_get_value_int32(env, args[6], &timeoutMs) != napi_ok || context->stateDir.empty() ||
        context->hostname.empty() || tunFd < 0 || tunMtu < 576 || tunMtu > 1500) {
        delete context;
        napi_throw_type_error(env, nullptr, "invalid tailnetVpnStart arguments");
        return nullptr;
    }
    context->tunFd = tunFd;
    context->tunMtu = tunMtu;
    context->timeoutMs = std::max(1000, std::min(static_cast<int>(timeoutMs), 60000));
    return QueueStartContext(env, context, "tailnetVpnStart");
}

void ExecuteStatusRead(napi_env, void *data)
{
    auto *context = static_cast<StatusReadContext *>(data);
    // 启动、关闭与网络操作可能持锁数秒；仅允许 worker 线程等待该锁
    // 或调用 Go 状态读取器。
    std::lock_guard<std::mutex> lock(gTailnetMutex);
    if (context->kind == StatusReadKind::Snapshot) {
        if (gInteractiveLoginRequested && gInteractiveLoginServer >= 0 &&
            gInteractiveLoginServer == gTailnetServer) {
            const std::string backend = ReadTsnetString(gInteractiveLoginServer, TsnetGetStatusJSON);
            if (backend.find("\"BackendState\":\"NeedsLogin\"") != std::string::npos) {
                // 在共享生命周期锁内只触发一次，避免并发状态轮询重复启动登录。
                gInteractiveLoginRequested = false;
                OH_LOG_Print(LOG_APP, LOG_INFO, 0, "TailnetProduct",
                    "TAILNET_AUTH_FLOW|stage=interactive-login-requested");
                TsnetStartLoginInteractive(gInteractiveLoginServer);
            }
        }
        context->snapshot = ReadSnapshotLocked(gTailnetServer);
        if (context->snapshot.running || !context->snapshot.started) {
            gInteractiveLoginServer = -1;
            gInteractiveLoginRequested = false;
        }
    } else if (context->kind == StatusReadKind::MuxSnapshot) {
        const int server = FindTailnetMuxServer(context->profileId);
        context->snapshot = ReadSnapshotLocked(server, context->profileId);
        if (server >= 0) {
            const std::string backend = ReadTsnetString(server, TsnetGetStatusJSON);
            MarkMuxNeedsLogin(context->snapshot, backend);
            if (context->snapshot.running) {
                TsnetTailnetMuxSetSelf(server, &context->profileId[0]);
            }
        }
        if (server < 0) {
            context->snapshot.error = "Tailnet mux profile is not attached";
        }
    } else if (context->kind == StatusReadKind::MuxProduct || context->kind == StatusReadKind::MuxBackend) {
        // 按稳定账号 ID 读取，不能沿用全局默认 server 导致节点串档。
        const int server = FindTailnetMuxServer(context->profileId);
        if (server >= 0) { context->text = ReadTsnetString(server,
            context->kind == StatusReadKind::MuxProduct ? TsnetGetProductStatusJSON : TsnetGetStatusJSON); }
    } else if (gTailnetServer >= 0) {
        context->text = context->kind == StatusReadKind::Product ?
            ReadTsnetString(gTailnetServer, TsnetGetProductStatusJSON) :
            FilterTailnetDnsDiagnostics(ReadTsnetString(gTailnetServer, TsnetGetMemoryLogs));
    }
}

void CompleteStatusRead(napi_env env, napi_status status, void *data)
{
    auto *context = static_cast<StatusReadContext *>(data);
    if (status != napi_ok) {
        Reject(env, context->deferred, "Tailnet status worker failed");
    } else {
        const bool snapshotRead = context->kind == StatusReadKind::Snapshot ||
            context->kind == StatusReadKind::MuxSnapshot;
        napi_resolve_deferred(env, context->deferred, snapshotRead ?
            MakeSnapshot(env, context->snapshot) : MakeString(env, context->text));
    }
    napi_delete_async_work(env, context->work);
    delete context;
}

napi_value QueueStatusRead(napi_env env, StatusReadKind kind, const std::string &profileId = "")
{
    auto *context = new StatusReadContext();
    context->kind = kind;
    context->profileId = profileId;
    napi_value promise = nullptr;
    if (napi_create_promise(env, &context->deferred, &promise) != napi_ok) {
        delete context;
        napi_throw_error(env, nullptr, "Failed to create Tailnet status promise");
        return nullptr;
    }
    napi_status status = napi_create_async_work(env, nullptr, MakeString(env, "tailnetStatusRead"),
        ExecuteStatusRead, CompleteStatusRead, context, &context->work);
    if (status == napi_ok) {
        status = napi_queue_async_work(env, context->work);
    }
    if (status != napi_ok) {
        Reject(env, context->deferred, "Failed to queue Tailnet status worker");
        if (context->work != nullptr) { napi_delete_async_work(env, context->work); }
        delete context;
    }
    return promise;
}

static napi_value TailnetStatus(napi_env env, napi_callback_info)
{
    return QueueStatusRead(env, StatusReadKind::Snapshot);
}

// 异步读取指定 profile 的状态，避免在 NAPI 调用线程等待生命周期锁。
static napi_value TailnetMuxStatus(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {};
    std::string profileId;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1 ||
        !ReadString(env, args[0], profileId) || !IsValidTailnetMuxProfileId(profileId)) {
        napi_throw_type_error(env, nullptr, "tailnetMuxStatus expects a valid profileId");
        return nullptr;
    }
    return QueueStatusRead(env, StatusReadKind::MuxSnapshot, profileId);
}

// 档案节点列表异步读取，避免 UI 线程等待 Go 状态锁。
static napi_value TailnetMuxProductStatus(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {};
    std::string profileId;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1 ||
        !ReadString(env, args[0], profileId) || !IsValidTailnetMuxProfileId(profileId)) {
        napi_throw_type_error(env, nullptr, "tailnetMuxProductStatus expects a valid profileId");
        return nullptr;
    }
    return QueueStatusRead(env, StatusReadKind::MuxProduct, profileId);
}

// 原始状态只供 Extension 内存投影使用，调用方不得直接持久化或记录。
static napi_value TailnetMuxBackendStatus(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {};
    std::string profileId;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1 ||
        !ReadString(env, args[0], profileId) || !IsValidTailnetMuxProfileId(profileId)) {
        napi_throw_type_error(env, nullptr, "invalid profileId");
        return nullptr;
    }
    return QueueStatusRead(env, StatusReadKind::MuxBackend, profileId);
}

static napi_value TailnetWatchProductStatus(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value callback = nullptr;
    napi_valuetype type = napi_undefined;
    if (napi_get_cb_info(env, info, &argc, &callback, nullptr, nullptr) != napi_ok || argc != 1 ||
        napi_typeof(env, callback, &type) != napi_ok || type != napi_function) {
        napi_throw_type_error(env, nullptr, "expected product status callback");
        return nullptr;
    }
    std::unique_lock<std::mutex> serverLock(gTailnetMutex, std::try_to_lock);
    if (!serverLock.owns_lock()) {
        napi_throw_error(env, nullptr, "Tailnet is busy; retain periodic status reconciliation");
        return nullptr;
    }
    ClearProductCallback();
    if (gTailnetServer < 0) {
        napi_throw_error(env, nullptr, "Tailnet is not started");
        return nullptr;
    }
    uint64_t token;
    {
        std::lock_guard<std::mutex> lock(gProductCallbackMutex);
        token = gProductCallbackToken;
        const napi_status result = napi_create_threadsafe_function(env, callback, nullptr,
            MakeString(env, "productStatusEvents"), 1, 1, nullptr, nullptr, nullptr, nullptr, &gProductCallback);
        if (result != napi_ok) {
            gProductCallback = nullptr;
            napi_throw_error(env, nullptr, "Failed to create product status callback");
            return nullptr;
        }
        napi_unref_threadsafe_function(env, gProductCallback);
    }
    if (TsnetSetProductStatusCallback(gTailnetServer, NotifyProductStatus, token) != 0) {
        ClearProductCallback();
        napi_throw_error(env, nullptr, "Failed to watch product status");
        return nullptr;
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

static napi_value TailnetUnwatchProductStatus(napi_env env, napi_callback_info)
{
    ClearProductCallback();
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

static napi_value TailnetProductStatus(napi_env env, napi_callback_info)
{
    return QueueStatusRead(env, StatusReadKind::Product);
}

static napi_value TailnetPing(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    auto *context = new PingContext();
    context->env = env;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || (argc != 1 && argc != 2) ||
        !ReadString(env, args[0], context->address) || context->address.empty() ||
        (argc == 2 && (!ReadString(env, args[1], context->profileId) || !IsValidTailnetMuxProfileId(context->profileId)))) {
        delete context;
        napi_throw_type_error(env, nullptr, "tailnetPing expects an IP address and optional profile ID");
        return nullptr;
    }
    napi_value promise = nullptr;
    napi_create_promise(env, &context->deferred, &promise);
    napi_value resourceName = MakeString(env, "tailnetPing");
    napi_create_async_work(env, nullptr, resourceName, ExecuteTailnetPing,
        CompleteTailnetPing, context, &context->work);
    napi_queue_async_work(env, context->work);
    return promise;
}

// 独立 Disco 探测：返回归一化的路径摘要（via/latencyMs/relayCode）。
// 与 tailnetPing 的 TSMP 诊断并存，旧调用点语义不变。
// 句柄在入队前于 gTailnetMutex 内绑定，worker 只使用该句柄，
// 因此探测期间不持锁，且旧会话关闭后不会误投到同名重挂的新会话。
static napi_value TailnetPingPath(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    auto *context = new PingContext();
    context->env = env;
    context->disco = true;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || (argc != 1 && argc != 2) ||
        !ReadString(env, args[0], context->address) || context->address.empty() ||
        (argc == 2 && (!ReadString(env, args[1], context->profileId) || !IsValidTailnetMuxProfileId(context->profileId)))) {
        delete context;
        napi_throw_type_error(env, nullptr, "tailnetPingPath expects an IP address and optional profile ID");
        return nullptr;
    }
    {
        std::lock_guard<std::mutex> lock(gTailnetMutex);
        context->server = context->profileId.empty() ? gTailnetServer : FindTailnetMuxServer(context->profileId);
    }
    if (context->server < 0) {
        const std::string error = context->profileId.empty() ? "Tailnet server is not started" :
            "Tailnet profile is not started";
        delete context;
        napi_throw_error(env, nullptr, error.c_str());
        return nullptr;
    }
    napi_value promise = nullptr;
    napi_status status = napi_create_promise(env, &context->deferred, &promise);
    if (status == napi_ok) {
        napi_value resourceName = MakeString(env, "tailnetPingPath");
        status = napi_create_async_work(env, nullptr, resourceName, ExecuteTailnetPing,
            CompleteTailnetPing, context, &context->work);
    }
    if (status != napi_ok) {
        // 创建异步工作失败：先 reject 已创建的 promise，再清理上下文，
        // 避免调用方永久等待一个不会完成的探测。
        if (promise != nullptr) {
            Reject(env, context->deferred, "Tailnet ping worker could not be created");
        }
        delete context;
        if (promise == nullptr) {
            napi_throw_error(env, nullptr, "Tailnet ping worker could not be created");
            return nullptr;
        }
        return promise;
    }
    if (napi_queue_async_work(env, context->work) != napi_ok) {
        Reject(env, context->deferred, "Tailnet ping worker could not be queued");
        napi_delete_async_work(env, context->work);
        delete context;
        return promise;
    }
    return promise;
}

static napi_value TailnetSetPhysicalInterface(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    std::string interfaceName;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1 ||
        !ReadString(env, args[0], interfaceName) || interfaceName.empty()) {
        napi_throw_type_error(env, nullptr, "tailnetSetPhysicalInterface expects an interface name");
        return nullptr;
    }
    const int result = TsnetSetPhysicalInterface(const_cast<char *>(interfaceName.c_str()));
    if (result != 0) {
        napi_throw_error(env, nullptr, std::strerror(result));
        return nullptr;
    }
    napi_value value = nullptr;
    napi_get_undefined(env, &value);
    return value;
}

static napi_value TailnetDnsDiagnostics(napi_env env, napi_callback_info)
{
    return QueueStatusRead(env, StatusReadKind::Dns);
}

static napi_value TailnetSocketCloseProbe(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    int32_t iterations = 0;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1 ||
        napi_get_value_int32(env, args[0], &iterations) != napi_ok || iterations <= 0 || iterations > 10000) {
        napi_throw_type_error(env, nullptr, "tailnetSocketCloseProbe expects 1..10000 iterations");
        return nullptr;
    }
    char result[1024] = {0};
    const int error = TsnetRunSocketCloseProbe(iterations, result, sizeof(result));
    if (error != 0) {
        napi_throw_error(env, nullptr, std::strerror(error));
        return nullptr;
    }
    return MakeString(env, result);
}

static napi_value TailnetTunProbe(napi_env env, napi_callback_info info)
{
    int32_t fd = -1;
    if (!GetSingleInt32Argument(env, info, &fd) || fd < 0) {
        return MakeString(env, "result=invalid");
    }
    pollfd poller{fd, POLLIN, 0};
    const int ready = poll(&poller, 1, 1000);
    if (ready <= 0) {
        return MakeString(env, ready == 0 ? "result=timeout" : "result=poll-error");
    }
    unsigned char buffer[2048] = {};
    const ssize_t size = read(fd, buffer, sizeof(buffer));
    if (size <= 0) {
        return MakeString(env, "result=read-error");
    }
    char result[64] = {};
    snprintf(result, sizeof(result), "result=packet|bytes=%lld|version=%u",
        static_cast<long long>(size), static_cast<unsigned>(buffer[0] >> 4));
    return MakeString(env, result);
}

static napi_value TailnetQueryDnsDiagnostics(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    auto *context = new DnsContext();
    context->env = env;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1 ||
        !ReadString(env, args[0], context->name) || context->name.empty()) {
        delete context;
        napi_throw_type_error(env, nullptr, "tailnetQueryDnsDiagnostics expects a hostname");
        return nullptr;
    }
    napi_value promise = nullptr;
    napi_create_promise(env, &context->deferred, &promise);
    napi_value resourceName = MakeString(env, "tailnetQueryDnsDiagnostics");
    napi_create_async_work(env, nullptr, resourceName, ExecuteDnsDiagnostics,
        CompleteDnsDiagnostics, context, &context->work);
    napi_queue_async_work(env, context->work);
    return promise;
}

// 一次性 DNS 域的故障矩阵使用当前 VPN 核心，阻塞工作置于 async worker。
static napi_value TailnetRunDnsFixture(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {};
    auto *context = new DnsContext();
    context->env = env;
    context->fixture = true;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2 ||
        !ReadString(env, args[0], context->server) || context->server.empty() || context->server.size() > 128 ||
        !ReadString(env, args[1], context->name) || context->name.empty() || context->name.size() > 128) {
        delete context;
        napi_throw_type_error(env, nullptr, "tailnetRunDnsFixture expects bounded server and test zone");
        return nullptr;
    }
    napi_value promise = nullptr;
    if (napi_create_promise(env, &context->deferred, &promise) != napi_ok) {
        delete context;
        napi_throw_error(env, nullptr, "DNS fixture promise failed");
        return nullptr;
    }
    napi_value name = MakeString(env, "tailnetRunDnsFixture");
    if (napi_create_async_work(env, nullptr, name, ExecuteDnsDiagnostics, CompleteDnsDiagnostics,
        context, &context->work) != napi_ok || napi_queue_async_work(env, context->work) != napi_ok) {
        Reject(env, context->deferred, "DNS fixture queue failed");
        if (context->work != nullptr) { napi_delete_async_work(env, context->work); }
        delete context;
    }
    return promise;
}

static napi_value TailnetStop(napi_env env, napi_callback_info info)
{
    (void)info;
    auto *context = new StopContext();
    context->env = env;
    return QueueStopContext(env, context);
}

static napi_value TailnetLogout(napi_env env, napi_callback_info info)
{
    (void)info;
    auto *context = new StopContext();
    context->env = env;
    napi_value promise = nullptr;
    napi_create_promise(env, &context->deferred, &promise);
    napi_value resourceName = MakeString(env, "tailnetLogout");
    napi_create_async_work(env, nullptr, resourceName, ExecuteLogout, CompleteLogout, context, &context->work);
    napi_queue_async_work(env, context->work);
    return promise;
}

static napi_value TailnetTcpExchange(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3) {
        napi_throw_type_error(env, nullptr, "tailnetTcpExchange expects address, payload and timeoutMs");
        return nullptr;
    }
    auto *context = new TcpContext();
    context->env = env;
    int32_t timeoutMs = 0;
    if (!ReadString(env, args[0], context->address) || !ReadString(env, args[1], context->payload) ||
        napi_get_value_int32(env, args[2], &timeoutMs) != napi_ok || context->address.empty()) {
        delete context;
        napi_throw_type_error(env, nullptr, "invalid tailnetTcpExchange arguments");
        return nullptr;
    }
    context->timeoutMs = std::max(1000, std::min(static_cast<int>(timeoutMs), 60000));
    napi_value promise = nullptr;
    napi_create_promise(env, &context->deferred, &promise);
    napi_value resourceName = MakeString(env, "tailnetTcpExchange");
    napi_create_async_work(env, nullptr, resourceName, ExecuteTcp, CompleteTcp, context, &context->work);
    napi_queue_async_work(env, context->work);
    return promise;
}

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports)
{
    napi_add_env_cleanup_hook(env, ClearProductCallback, nullptr);
    napi_property_descriptor descriptors[] = {
        {"add", nullptr, Add, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"probeLibTailscale", nullptr, ProbeLibTailscale, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetClientIdentity", nullptr, TailnetClientIdentity, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"probeFd", nullptr, ProbeFd, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tunLoopback", nullptr, TunLoopback, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetStart", nullptr, TailnetStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetVpnStart", nullptr, TailnetVpnStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxStart", nullptr, TailnetMuxStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxAttach", nullptr, TailnetMuxAttach, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxDetach", nullptr, TailnetMuxDetach, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxSetExit", nullptr, TailnetMuxSetExit, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxUpdateTun", nullptr, TailnetMuxUpdateTun, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxStatus", nullptr, TailnetMuxStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxProductStatus", nullptr, TailnetMuxProductStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxBackendStatus", nullptr, TailnetMuxBackendStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxEffective", nullptr, TailnetMuxEffective, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxEchoListen", nullptr, TailnetMuxEchoListen, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxSetRoutes", nullptr, TailnetMuxSetRoutes, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxConflicts", nullptr, TailnetMuxConflicts, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxCounters", nullptr, TailnetMuxCounters, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetMuxRouteCounters", nullptr, TailnetMuxRouteCounters, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetTunProbe", nullptr, TailnetTunProbe, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetTaildrop", nullptr, TailnetTaildrop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetStatus", nullptr, TailnetStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetProductStatus", nullptr, TailnetProductStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetWatchProductStatus", nullptr, TailnetWatchProductStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetUnwatchProductStatus", nullptr, TailnetUnwatchProductStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetPing", nullptr, TailnetPing, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetPingPath", nullptr, TailnetPingPath, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetSetPhysicalInterface", nullptr, TailnetSetPhysicalInterface, nullptr, nullptr, nullptr,
            napi_default, nullptr},
        {"tailnetDnsDiagnostics", nullptr, TailnetDnsDiagnostics, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetSocketCloseProbe", nullptr, TailnetSocketCloseProbe, nullptr, nullptr, nullptr,
            napi_default, nullptr},
        {"tailnetQueryDnsDiagnostics", nullptr, TailnetQueryDnsDiagnostics, nullptr, nullptr, nullptr,
            napi_default, nullptr},
        {"tailnetRunDnsFixture", nullptr, TailnetRunDnsFixture, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetStop", nullptr, TailnetStop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetLogout", nullptr, TailnetLogout, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tailnetTcpExchange", nullptr, TailnetTcpExchange, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(descriptors) / sizeof(descriptors[0]), descriptors);
    RegisterWireGuardExports(env, exports);
    RegisterDnsProbeExports(env, exports);
    RegisterRuntimeProbe(env, exports);
    RegisterTaildropExports(env, exports);
    return exports;
}
EXTERN_C_END

static napi_module module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "entry",
    .nm_priv = nullptr,
    .reserved = {nullptr},
};

extern "C" __attribute__((constructor)) void RegisterEntryModule(void)
{
    napi_module_register(&module);
}
