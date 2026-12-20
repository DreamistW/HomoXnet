#include "napi_dns_probe.h"
#include "napi_shared.h"
#include "napi_dns_wire.h"
#include "http_socket_snapshot.h"
#include <hilog/log.h>

#include <algorithm>
#include <arpa/inet.h>
#include <cerrno>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <unistd.h>
#include <vector>

namespace {

using homoxnet::EncodeDnsName;
using homoxnet::SummarizeDnsResponse;

// 系统 DNS 探针的异步工作上下文；diagnostics 承载脱敏后的结果行。
struct DnsQueryContext {
    napi_env env = nullptr;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string server;
    std::string name;
    int timeoutMs = 5000;
    int queryType = 1;
    std::string diagnostics;
    std::string error;
};

// 解析 host:port（兼容 [v6]:port 方括号形式）；非法地址即失败。
bool SplitServerAddress(const std::string &address, std::string &host, std::string &service, std::string &error)
{
    if (!address.empty() && address.front() == '[') {
        const size_t end = address.find("]:");
        if (end == std::string::npos) {
            error = "Invalid bracketed DNS server address";
            return false;
        }
        host = address.substr(1, end - 1);
        service = address.substr(end + 2);
        return true;
    }
    const size_t split = address.rfind(':');
    if (split == std::string::npos || split == 0 || split + 1 >= address.size()) {
        error = "DNS server must be host:port";
        return false;
    }
    host = address.substr(0, split);
    service = address.substr(split + 1);
    return true;
}

// 构造标准查询报文：固定 ID 0x1234、RD=1、QDCOUNT=1 与 A/AAAA qtype。
bool BuildDnsQuery(const std::string &name, int queryType, std::vector<uint8_t> &query, std::string &error)
{
    query.assign(12, 0);
    query[0] = 0x12;
    query[1] = 0x34;
    query[2] = 0x01;
    query[5] = 0x01;
    if (!EncodeDnsName(name, query, error)) {
        return false;
    }
    query.push_back(0x00);
    query.push_back(static_cast<uint8_t>(queryType));
    query.push_back(0x00);
    query.push_back(0x01);
    return true;
}

void ExecuteSystemDnsQuery(napi_env, void *data)
{
    auto *context = static_cast<DnsQueryContext *>(data);
    std::string host;
    std::string service;
    if (!SplitServerAddress(context->server, host, service, context->error)) {
        return;
    }

    addrinfo hints = {};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;
    hints.ai_protocol = IPPROTO_UDP;
    addrinfo *addresses = nullptr;
    const int lookup = getaddrinfo(host.c_str(), service.c_str(), &hints, &addresses);
    if (lookup != 0) {
        context->error = std::string("DNS server lookup failed: ") + gai_strerror(lookup);
        return;
    }

    std::vector<uint8_t> query;
    if (!BuildDnsQuery(context->name, context->queryType, query, context->error)) {
        freeaddrinfo(addresses);
        return;
    }

    int fd = -1;
    addrinfo *selected = nullptr;
    for (addrinfo *candidate = addresses; candidate != nullptr; candidate = candidate->ai_next) {
        fd = socket(candidate->ai_family, candidate->ai_socktype, candidate->ai_protocol);
        if (fd >= 0) {
            selected = candidate;
            break;
        }
    }
    if (fd < 0 || selected == nullptr) {
        context->error = std::string("DNS UDP socket failed: ") + std::strerror(errno);
        freeaddrinfo(addresses);
        return;
    }

    const ssize_t sent = sendto(fd, query.data(), query.size(), 0, selected->ai_addr, selected->ai_addrlen);
    if (sent != static_cast<ssize_t>(query.size())) {
        context->error = std::string("DNS UDP send failed: ") + std::strerror(errno);
        close(fd);
        freeaddrinfo(addresses);
        return;
    }

    pollfd item = {fd, POLLIN | POLLERR | POLLHUP, 0};
    const int pollResult = poll(&item, 1, context->timeoutMs);
    if (pollResult == 0) {
        context->error = "DNS UDP receive timed out";
        close(fd);
        freeaddrinfo(addresses);
        return;
    }
    if (pollResult < 0) {
        context->error = std::string("DNS UDP poll failed: ") + std::strerror(errno);
        close(fd);
        freeaddrinfo(addresses);
        return;
    }

    uint8_t buffer[2048] = {0};
    const ssize_t received = recvfrom(fd, buffer, sizeof(buffer), 0, nullptr, nullptr);
    close(fd);
    freeaddrinfo(addresses);
    if (received <= 0) {
        context->error = std::string("DNS UDP receive failed: ") + std::strerror(errno);
        return;
    }
    if (!SummarizeDnsResponse(buffer, static_cast<size_t>(received), context->diagnostics, context->error)) {
        if (context->error.empty()) {
            context->error = "invalid DNS response";
        }
    }
}

/* G6：DNS over TCP（RFC 1035 §4.2.2）端到端探针：连接后按 2 字节大端长度
   前缀发送查询并读取同格式响应；经 TUN 路由到隧道私有 DNS 服务器。 */
void ExecuteTcpSystemDnsQuery(napi_env, void *data)
{
    auto *context = static_cast<DnsQueryContext *>(data);
    std::string host;
    std::string service;
    if (!SplitServerAddress(context->server, host, service, context->error)) {
        return;
    }

    addrinfo hints = {};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    addrinfo *addresses = nullptr;
    const int lookup = getaddrinfo(host.c_str(), service.c_str(), &hints, &addresses);
    if (lookup != 0) {
        context->error = std::string("DNS TCP server lookup failed: ") + gai_strerror(lookup);
        return;
    }

    std::vector<uint8_t> query;
    if (!BuildDnsQuery(context->name, context->queryType, query, context->error)) {
        freeaddrinfo(addresses);
        return;
    }

    int fd = -1;
    addrinfo *selected = nullptr;
    for (addrinfo *candidate = addresses; candidate != nullptr; candidate = candidate->ai_next) {
        fd = socket(candidate->ai_family, candidate->ai_socktype, candidate->ai_protocol);
        if (fd >= 0) {
            selected = candidate;
            break;
        }
    }
    if (fd < 0 || selected == nullptr) {
        context->error = std::string("DNS TCP socket failed: ") + std::strerror(errno);
        freeaddrinfo(addresses);
        return;
    }

    // 非阻塞连接 + 有界等待：断网/暂停期间 SYN 无响应时按 timeoutMs 明确超时，
    // 不能依赖内核 SYN 重试把探针挂起数分钟。
    const int socket_flags = fcntl(fd, F_GETFL, 0);
    if (socket_flags < 0 || fcntl(fd, F_SETFL, socket_flags | O_NONBLOCK) != 0) {
        context->error = std::string("DNS TCP nonblocking setup failed: ") + std::strerror(errno);
        close(fd);
        freeaddrinfo(addresses);
        return;
    }
    if (connect(fd, selected->ai_addr, selected->ai_addrlen) != 0 && errno != EINPROGRESS) {
        context->error = std::string("DNS TCP connect failed: ") + std::strerror(errno);
        close(fd);
        freeaddrinfo(addresses);
        return;
    }
    pollfd connect_item = {fd, POLLOUT, 0};
    const int connect_poll = poll(&connect_item, 1, context->timeoutMs);
    if (connect_poll == 0) {
        context->error = "DNS TCP connect timed out";
        close(fd);
        freeaddrinfo(addresses);
        return;
    }
    if (connect_poll < 0) {
        context->error = std::string("DNS TCP connect poll failed: ") + std::strerror(errno);
        close(fd);
        freeaddrinfo(addresses);
        return;
    }
    int connect_error = 0;
    socklen_t connect_error_length = sizeof(connect_error);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &connect_error, &connect_error_length) != 0 || connect_error != 0) {
        context->error = std::string("DNS TCP connect failed: ") +
            std::strerror(connect_error != 0 ? connect_error : errno);
        close(fd);
        freeaddrinfo(addresses);
        return;
    }
    if (socket_flags >= 0) { fcntl(fd, F_SETFL, socket_flags); }

    const size_t query_size = query.size();
    const uint8_t framed_header[2] = {
        static_cast<uint8_t>(query_size >> 8), static_cast<uint8_t>(query_size & 0xff)
    };
    size_t sent_total = 0;
    bool send_failed = false;
    for (const auto chunk : {std::pair<const uint8_t *, size_t>(framed_header, sizeof(framed_header)),
                             std::pair<const uint8_t *, size_t>(query.data(), query_size)}) {
        size_t offset = 0;
        while (offset < chunk.second) {
            const ssize_t sent = send(fd, chunk.first + offset, chunk.second - offset, 0);
            if (sent <= 0) { send_failed = true; break; }
            offset += static_cast<size_t>(sent);
        }
        if (send_failed) break;
        sent_total += chunk.second;
    }
    if (send_failed || sent_total != query_size + sizeof(framed_header)) {
        context->error = std::string("DNS TCP send failed: ") + std::strerror(errno);
        close(fd);
        freeaddrinfo(addresses);
        return;
    }

    auto read_exact = [fd](uint8_t *target, size_t total, std::string *error) -> bool {
        size_t received_total = 0;
        while (received_total < total) {
            pollfd item = {fd, POLLIN, 0};
            const int pollResult = poll(&item, 1, 15000);
            if (pollResult == 0) { *error = "DNS TCP receive timed out"; return false; }
            if (pollResult < 0) {
                *error = std::string("DNS TCP poll failed: ") + std::strerror(errno);
                return false;
            }
            const ssize_t received = recv(fd, target + received_total, total - received_total, 0);
            if (received <= 0) {
                *error = std::string("DNS TCP receive failed: ") + std::strerror(errno);
                return false;
            }
            received_total += static_cast<size_t>(received);
        }
        return true;
    };

    uint8_t response_header[2] = {0, 0};
    if (!read_exact(response_header, sizeof(response_header), &context->error)) {
        close(fd);
        freeaddrinfo(addresses);
        return;
    }
    const size_t response_size = (static_cast<size_t>(response_header[0]) << 8) | response_header[1];
    if (response_size == 0 || response_size > 4096) {
        context->error = "DNS TCP response size invalid";
        close(fd);
        freeaddrinfo(addresses);
        return;
    }
    std::vector<uint8_t> response(response_size, 0);
    if (!read_exact(response.data(), response_size, &context->error)) {
        close(fd);
        freeaddrinfo(addresses);
        return;
    }
    close(fd);
    freeaddrinfo(addresses);
    if (!SummarizeDnsResponse(response.data(), response_size, context->diagnostics, context->error)) {
        if (context->error.empty()) {
            context->error = "invalid DNS response";
        }
    }
}

void ExecuteEgressResolve(napi_env, void *data)
{
    auto *context = static_cast<DnsQueryContext *>(data);
    const auto started = std::chrono::steady_clock::now();
    addrinfo hints = {};
    hints.ai_family = AF_INET;
    addrinfo *addresses = nullptr;
    const int code = getaddrinfo("connectivitycheck.platform.hicloud.com", nullptr, &hints, &addresses);
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - started).count();
    context->diagnostics = "code=" + std::to_string(code) + "|elapsed_ms=" + std::to_string(elapsed);
    if (code == 0 && addresses != nullptr && addresses->ai_family == AF_INET) {
        char address[INET_ADDRSTRLEN] = {};
        inet_ntop(AF_INET, &reinterpret_cast<sockaddr_in *>(addresses->ai_addr)->sin_addr, address, sizeof(address));
        context->diagnostics += "|address=" + std::string(address);
    }
    if (addresses != nullptr) { freeaddrinfo(addresses); }
}

void CompleteSystemDnsQuery(napi_env env, napi_status status, void *data)
{
    auto *context = static_cast<DnsQueryContext *>(data);
    if (status != napi_ok) {
        Reject(env, context->deferred, "system DNS query worker failed");
    } else if (!context->error.empty()) {
        Reject(env, context->deferred, context->error);
    } else {
        napi_resolve_deferred(env, context->deferred, MakeString(env, context->diagnostics));
    }
    napi_delete_async_work(env, context->work);
    delete context;
}

// 共用参数装配：server、name、timeoutMs(1..15000) 与可选 A/AAAA qtype。
DnsQueryContext *CreateDnsQueryContext(napi_env env, napi_callback_info info, size_t argc,
    const char *usage, bool *fatal)
{
    napi_value args[4] = {nullptr, nullptr, nullptr, nullptr};
    auto *context = new DnsQueryContext();
    context->env = env;
    int32_t timeoutMs = 0;
    int32_t queryType = 1;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || (argc != 3 && argc != 4) ||
        !ReadString(env, args[0], context->server) || !ReadString(env, args[1], context->name) ||
        napi_get_value_int32(env, args[2], &timeoutMs) != napi_ok || context->server.empty() ||
        context->name.empty() || (argc == 4 && napi_get_value_int32(env, args[3], &queryType) != napi_ok) ||
        (queryType != 1 && queryType != 28)) {
        delete context;
        napi_throw_type_error(env, nullptr, usage);
        *fatal = true;
        return nullptr;
    }
    context->timeoutMs = std::max(1000, std::min(static_cast<int>(timeoutMs), 15000));
    context->queryType = queryType;
    return context;
}

napi_value QueueDnsQuery(napi_env env, DnsQueryContext *context, const char *resourceName,
    napi_async_execute_callback execute)
{
    napi_value promise = nullptr;
    napi_create_promise(env, &context->deferred, &promise);
    napi_value name = MakeString(env, resourceName);
    napi_create_async_work(env, nullptr, name, execute, CompleteSystemDnsQuery, context, &context->work);
    napi_queue_async_work(env, context->work);
    return promise;
}

} // namespace

void RegisterDnsProbeExports(napi_env env, napi_value exports)
{
    napi_property_descriptor descriptors[] = {
        {"systemTcpExchange", nullptr, [](napi_env env, napi_callback_info info) -> napi_value {
            size_t argc = 3;
            napi_value args[3] = {nullptr, nullptr, nullptr};
            if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3) {
                napi_throw_type_error(env, nullptr, "systemTcpExchange expects address, payload and timeoutMs");
                return nullptr;
            }
            auto *context = new TcpContext();
            context->env = env;
            context->systemSocket = true;
            int32_t timeoutMs = 0;
            if (!ReadString(env, args[0], context->address) || !ReadString(env, args[1], context->payload) ||
                napi_get_value_int32(env, args[2], &timeoutMs) != napi_ok || context->address.empty()) {
                delete context;
                napi_throw_type_error(env, nullptr, "invalid systemTcpExchange arguments");
                return nullptr;
            }
            context->timeoutMs = std::max(1000, std::min(static_cast<int>(timeoutMs), 60000));
            napi_value promise = nullptr;
            napi_create_promise(env, &context->deferred, &promise);
            napi_value resourceName = MakeString(env, "systemTcpExchange");
            napi_create_async_work(env, nullptr, resourceName, ExecuteTcp, CompleteTcp, context, &context->work);
            napi_queue_async_work(env, context->work);
            return promise;
        }, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"systemHttpSocketSnapshot", nullptr, [](napi_env env, napi_callback_info info) -> napi_value {
            size_t argc = 1;
            napi_value argument = nullptr;
            std::string targets;
            if (napi_get_cb_info(env, info, &argc, &argument, nullptr, nullptr) != napi_ok || argc != 1 ||
                !ReadString(env, argument, targets)) {
                return MakeString(env, "result=invalid-targets");
            }
            return MakeString(env, HttpSocketSnapshot(targets));
        }, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"systemTcpSocketState", nullptr, [](napi_env env, napi_callback_info info) -> napi_value {
            size_t argc = 1;
            napi_value argument = nullptr;
            int32_t fd = -1;
            if (napi_get_cb_info(env, info, &argc, &argument, nullptr, nullptr) != napi_ok || argc != 1 ||
                napi_get_value_int32(env, argument, &fd) != napi_ok || fd < 0) {
                return MakeString(env, "result=invalid-fd");
            }
            return MakeString(env, TcpSocketState(fd));
        }, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"systemEgressResolve", nullptr, [](napi_env env, napi_callback_info info) -> napi_value {
            auto *context = new DnsQueryContext();
            context->env = env;
            napi_value promise = nullptr;
            napi_create_promise(env, &context->deferred, &promise);
            const napi_value resourceName = MakeString(env, "systemEgressResolve");
            napi_create_async_work(env, nullptr, resourceName, ExecuteEgressResolve,
                CompleteSystemDnsQuery, context, &context->work);
            napi_queue_async_work(env, context->work);
            return promise;
        }, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"systemDnsQuery", nullptr, [](napi_env env, napi_callback_info info) -> napi_value {
            bool fatal = false;
            auto *context = CreateDnsQueryContext(env, info, 4,
                "systemDnsQuery expects server, name, timeoutMs and optional A/AAAA type", &fatal);
            if (fatal) { return nullptr; }
            return QueueDnsQuery(env, context, "systemDnsQuery", ExecuteSystemDnsQuery);
        }, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"systemTcpDnsQuery", nullptr, [](napi_env env, napi_callback_info info) -> napi_value {
            bool fatal = false;
            auto *context = CreateDnsQueryContext(env, info, 4,
                "systemTcpDnsQuery expects server, name, timeoutMs and optional A/AAAA type", &fatal);
            if (fatal) { return nullptr; }
            return QueueDnsQuery(env, context, "systemTcpDnsQuery", ExecuteTcpSystemDnsQuery);
        }, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(descriptors) / sizeof(descriptors[0]), descriptors);
}
