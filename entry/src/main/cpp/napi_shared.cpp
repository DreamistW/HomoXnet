#include "napi_shared.h"

#include "libvpncore.h"
#include <hilog/log.h>

#include <arpa/inet.h>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <map>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <vector>

// 定义见 napi_shared.h；napi_init.cpp 的启动/停止与状态读取共享该状态。
std::mutex gTailnetMutex;
int gTailnetServer = -1;

namespace {

std::mutex gTailnetMuxRegistryMutex;
std::map<std::string, int> gTailnetMuxProfiles;

}

bool IsValidTailnetMuxProfileId(const std::string &profileId)
{
    if (profileId.empty() || profileId.size() > 64) {
        return false;
    }
    for (size_t index = 0; index < profileId.size(); ++index) {
        const unsigned char value = static_cast<unsigned char>(profileId[index]);
        if (!((value >= 'a' && value <= 'z') || (value >= '0' && value <= '9') ||
            value == '-' || value == '_')) {
            return false;
        }
        if (index == 0 && !((value >= 'a' && value <= 'z') || (value >= '0' && value <= '9'))) {
            return false;
        }
    }
    return true;
}

bool RegisterTailnetMuxProfile(const std::string &profileId, int server)
{
    if (!IsValidTailnetMuxProfileId(profileId) || server < 0) {
        return false;
    }
    std::lock_guard<std::mutex> lock(gTailnetMuxRegistryMutex);
    return gTailnetMuxProfiles.emplace(profileId, server).second;
}

int FindTailnetMuxServer(const std::string &profileId)
{
    std::lock_guard<std::mutex> lock(gTailnetMuxRegistryMutex);
    const auto found = gTailnetMuxProfiles.find(profileId);
    return found == gTailnetMuxProfiles.end() ? -1 : found->second;
}

bool RemoveTailnetMuxProfile(const std::string &profileId, int &server)
{
    std::lock_guard<std::mutex> lock(gTailnetMuxRegistryMutex);
    const auto found = gTailnetMuxProfiles.find(profileId);
    if (found == gTailnetMuxProfiles.end()) {
        return false;
    }
    server = found->second;
    gTailnetMuxProfiles.erase(found);
    return true;
}

std::vector<TailnetMuxSession> SnapshotTailnetMuxProfiles()
{
    std::lock_guard<std::mutex> lock(gTailnetMuxRegistryMutex);
    std::vector<TailnetMuxSession> result;
    result.reserve(gTailnetMuxProfiles.size());
    for (const auto &profile : gTailnetMuxProfiles) {
        TailnetMuxSession session;
        session.profileId = profile.first;
        session.server = profile.second;
        result.push_back(session);
    }
    return result;
}

size_t TailnetMuxProfileCount()
{
    std::lock_guard<std::mutex> lock(gTailnetMuxRegistryMutex);
    return gTailnetMuxProfiles.size();
}

int AnyTailnetMuxServer()
{
    std::lock_guard<std::mutex> lock(gTailnetMuxRegistryMutex);
    return gTailnetMuxProfiles.empty() ? -1 : gTailnetMuxProfiles.begin()->second;
}

void ClearTailnetMuxProfiles()
{
    std::lock_guard<std::mutex> lock(gTailnetMuxRegistryMutex);
    gTailnetMuxProfiles.clear();
}

bool ReadString(napi_env env, napi_value value, std::string &out)
{
    size_t length = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) {
        return false;
    }
    std::string buffer(length + 1, '\0');
    size_t copied = 0;
    if (napi_get_value_string_utf8(env, value, &buffer[0], buffer.size(), &copied) != napi_ok) {
        return false;
    }
    buffer.resize(copied);
    out = std::move(buffer);
    return true;
}

napi_value MakeString(napi_env env, const std::string &value)
{
    napi_value result = nullptr;
    napi_create_string_utf8(env, value.c_str(), value.size(), &result);
    return result;
}

void Reject(napi_env env, napi_deferred deferred, const std::string &message)
{
    napi_value text = MakeString(env, message);
    napi_value error = nullptr;
    napi_create_error(env, nullptr, text, &error);
    napi_reject_deferred(env, deferred, error);
}

std::string ReadTsnetString(int server, int (*reader)(int, char *, size_t))
{
    char buffer[65536] = {0};
    return reader(server, buffer, sizeof(buffer)) == 0 ? std::string(buffer) : std::string();
}

std::string RedactAuthUrls(const std::string &value)
{
    const std::string prefix = "https://login.tailscale.com/";
    const std::string replacement = "<redacted-auth-url>";
    std::string result = value;
    size_t start = result.find(prefix);
    while (start != std::string::npos) {
        size_t end = result.find_first_of(" \t\r\n\"'", start);
        if (end == std::string::npos) {
            end = result.size();
        }
        result.replace(start, end - start, replacement);
        start = result.find(prefix, start + replacement.size());
    }
    return result;
}

std::string ReadTsnetError(int server)
{
    return RedactAuthUrls(ReadTsnetString(server, TsnetErrmsg));
}

long long TcpElapsedMs(const TcpContext *context)
{
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - context->startedAt).count();
}

void LogSystemTcpPhase(const TcpContext *context, const char *phase, const char *result)
{
    if (!context->systemSocket) {
        return;
    }
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, "ProductProbe",
        "TAILNET_SYSTEM_TCP_PHASE|phase=%{public}s|result=%{public}s|elapsedMs=%{public}lld"
        "|address=%{public}s|responseBytes=%{public}zu",
        phase, result, TcpElapsedMs(context), context->address.c_str(), context->response.size());
}

void ExchangeTcpFd(TcpContext *context, int fd)
{
    struct timeval timeout = {context->timeoutMs / 1000, (context->timeoutMs % 1000) * 1000};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));

    size_t sent = 0;
    while (sent < context->payload.size()) {
        const ssize_t count = write(fd, context->payload.data() + sent, context->payload.size() - sent);
        if (count <= 0) {
            context->error = std::string("TCP write failed: ") + std::strerror(errno);
            LogSystemTcpPhase(context, "write", "fail");
            close(fd);
            return;
        }
        sent += static_cast<size_t>(count);
    }
    LogSystemTcpPhase(context, "write", "pass");
    bool receivedAny = false;
    char buffer[4096];
    while (context->response.size() < 65536) {
        pollfd pollItem = {fd, POLLIN | POLLHUP | POLLERR, 0};
        const int waitMs = receivedAny ? 200 : context->timeoutMs;
        const int pollResult = poll(&pollItem, 1, waitMs);
        if (pollResult == 0) {
            if (!receivedAny) {
                context->error = "TCP receive timed out";
            }
            break;
        }
        if (pollResult < 0) {
            context->error = std::string("TCP poll failed: ") + std::strerror(errno);
            break;
        }
        const ssize_t count = read(fd, buffer, sizeof(buffer));
        if (count > 0) {
            if (!receivedAny) {
                LogSystemTcpPhase(context, "read-first-byte", "pass");
            }
            receivedAny = true;
            context->response.append(buffer, static_cast<size_t>(count));
            continue;
        }
        if (count == 0) {
            break;
        }
        context->error = std::string("TCP read failed: ") + std::strerror(errno);
        break;
    }
    LogSystemTcpPhase(context, "read-complete", context->error.empty() ? "pass" : "fail");
    close(fd);
}

int ConnectSystemTcp(const std::string &address, int timeoutMs, std::string &error)
{
    std::string host;
    std::string service;
    if (!address.empty() && address.front() == '[') {
        const size_t end = address.find("]:");
        if (end == std::string::npos) {
            error = "Invalid bracketed TCP address";
            return -1;
        }
        host = address.substr(1, end - 1);
        service = address.substr(end + 2);
    } else {
        const size_t split = address.rfind(':');
        if (split == std::string::npos || split == 0 || split + 1 >= address.size()) {
            error = "TCP address must be host:port";
            return -1;
        }
        host = address.substr(0, split);
        service = address.substr(split + 1);
    }

    addrinfo hints = {};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    addrinfo *addresses = nullptr;
    const int lookup = getaddrinfo(host.c_str(), service.c_str(), &hints, &addresses);
    if (lookup != 0) {
        error = std::string("TCP address lookup failed: ") + gai_strerror(lookup);
        return -1;
    }

    int connectedFd = -1;
    for (addrinfo *candidate = addresses; candidate != nullptr; candidate = candidate->ai_next) {
        const int fd = socket(candidate->ai_family, candidate->ai_socktype, candidate->ai_protocol);
        if (fd < 0) {
            continue;
        }
        const int flags = fcntl(fd, F_GETFL, 0);
        if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
            close(fd);
            continue;
        }
        int result = connect(fd, candidate->ai_addr, candidate->ai_addrlen);
        if (result < 0 && errno == EINPROGRESS) {
            pollfd item = {fd, POLLOUT | POLLERR | POLLHUP, 0};
            result = poll(&item, 1, timeoutMs);
            if (result > 0) {
                int socketError = 0;
                socklen_t length = sizeof(socketError);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) < 0 || socketError != 0) {
                    errno = socketError == 0 ? errno : socketError;
                    result = -1;
                } else {
                    result = 0;
                }
            } else if (result == 0) {
                errno = ETIMEDOUT;
                result = -1;
            }
        }
        if (result == 0) {
            fcntl(fd, F_SETFL, flags);
            connectedFd = fd;
            break;
        }
        close(fd);
    }
    freeaddrinfo(addresses);
    if (connectedFd < 0) {
        error = std::string("System TCP connect failed: ") + std::strerror(errno);
    }
    return connectedFd;
}

void ExecuteTcp(napi_env, void *data)
{
    auto *context = static_cast<TcpContext *>(data);
    if (context->systemSocket) {
        context->startedAt = std::chrono::steady_clock::now();
        LogSystemTcpPhase(context, "start", "begin");
        const int fd = ConnectSystemTcp(context->address, context->timeoutMs, context->error);
        if (fd >= 0) {
            LogSystemTcpPhase(context, "connect", "pass");
            ExchangeTcpFd(context, fd);
        } else {
            LogSystemTcpPhase(context, "connect", "fail");
        }
        return;
    }

    std::lock_guard<std::mutex> lock(gTailnetMutex);
    if (gTailnetServer < 0) {
        context->error = "Tailnet server is not started";
        return;
    }
    int fd = -1;
    char network[] = "tcp";
    if (TsnetDial(gTailnetServer, network, &context->address[0], &fd) != 0 || fd < 0) {
        context->error = ReadTsnetError(gTailnetServer);
        if (context->error.empty()) {
            context->error = "TsnetDial failed";
        }
        return;
    }
    ExchangeTcpFd(context, fd);
}

void CompleteTcp(napi_env env, napi_status status, void *data)
{
    auto *context = static_cast<TcpContext *>(data);
    if (status != napi_ok) {
        Reject(env, context->deferred, "Tailnet TCP worker failed");
    } else if (!context->error.empty()) {
        Reject(env, context->deferred, context->error);
    } else {
        napi_resolve_deferred(env, context->deferred, MakeString(env, context->response));
    }
    napi_delete_async_work(env, context->work);
    delete context;
}
