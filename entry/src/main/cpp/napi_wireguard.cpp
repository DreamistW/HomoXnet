#include "napi_wireguard.h"
#include "libvpncore.h"
#include <hilog/log.h>

#include <algorithm>
#include <arpa/inet.h>
#include <cerrno>
#include <cstring>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <unistd.h>
#include <vector>

namespace {

napi_value MakeString(napi_env env, const std::string &value)
{
    napi_value result = nullptr;
    napi_create_string_utf8(env, value.c_str(), value.size(), &result);
    return result;
}

// 失败 JSON 携带 errno 名称，弹窗与日志无需翻源码即可理解 code=N 的含义。
const char *ErrnoName(int code)
{
    switch (code) {
        case EPERM:
            return "EPERM";
        case ENOENT:
            return "ENOENT";
        case EIO:
            return "EIO";
        case EAGAIN:
            return "EAGAIN";
        case ENOMEM:
            return "ENOMEM";
        case EACCES:
            return "EACCES";
        case EBUSY:
            return "EBUSY";
        case EINVAL:
            return "EINVAL";
        case ENOSPC:
            return "ENOSPC";
        case EADDRINUSE:
            return "EADDRINUSE";
        case EADDRNOTAVAIL:
            return "EADDRNOTAVAIL";
        case ENETUNREACH:
            return "ENETUNREACH";
        default:
            return "UNKNOWN";
    }
}

bool ReadString(napi_env env, napi_value value, std::string &output)
{
    size_t length = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) {
        return false;
    }
    std::vector<char> buffer(length + 1, '\0');
    size_t written = 0;
    if (napi_get_value_string_utf8(env, value, buffer.data(), buffer.size(), &written) != napi_ok) {
        return false;
    }
    output.assign(buffer.data(), written);
    // NAPI 临时拷贝也可能含密钥，显式擦除后再释放缓冲。
    volatile char *temporary = buffer.data();
    for (size_t i = 0; i < buffer.size(); ++i) { temporary[i] = 0; }
    return true;
}

napi_value WireGuardUdpProbe(napi_env env, napi_callback_info info)
{
    (void)info;
    char result[512] = {};
    if (TsnetRunWireGuardUDPProbe(result, sizeof(result)) != 0) {
        return MakeString(env, "engine=unavailable|udp=error");
    }
    OH_LOG_INFO(LOG_APP, "WIREGUARD_UDP_PROBE %{public}s", result);
    return MakeString(env, result);
}

napi_value WireGuardUdpExchange(napi_env env, napi_callback_info info)
{
    size_t argc = 5;
    napi_value args[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
    std::string address;
    std::string payload;
    int32_t port = 0;
    int32_t timeoutMs = 0;
    int32_t payloadLength = 0;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc < 4 || argc > 5 ||
        !ReadString(env, args[0], address) || napi_get_value_int32(env, args[1], &port) != napi_ok ||
        !ReadString(env, args[2], payload) || napi_get_value_int32(env, args[3], &timeoutMs) != napi_ok ||
        (argc == 5 && napi_get_value_int32(env, args[4], &payloadLength) != napi_ok)) {
        napi_throw_type_error(env, nullptr, "wireGuardUdpExchange expects address, port, payload, timeoutMs and optional length");
        return nullptr;
    }
    // 大报文分支在进程内生成确定性模式，越过 Want 参数尺寸限制，
    // 用于验证 TUN MTU 之下的真实 IP 分片往返。
    const bool generated = payloadLength > 4096;
    if (generated && payloadLength > 16000) {
        return MakeString(env, "pass=false|error=invalid-argument");
    }
    if (port <= 0 || port > 65535 || timeoutMs <= 0 || timeoutMs > 10000 ||
        (!generated && (payload.empty() || payload.size() > 4096))) {
        return MakeString(env, "pass=false|error=invalid-argument");
    }
    std::vector<char> request;
    if (generated) {
        request.resize(static_cast<size_t>(payloadLength));
        for (size_t index = 0; index < request.size(); ++index) {
            request[index] = static_cast<char>((index * 31 + 7) & 0xff);
        }
    } else {
        request.assign(payload.begin(), payload.end());
    }

    sockaddr_storage peer = {};
    socklen_t peerLength = 0;
    int family = AF_UNSPEC;
    auto *peer4 = reinterpret_cast<sockaddr_in *>(&peer);
    if (inet_pton(AF_INET, address.c_str(), &peer4->sin_addr) == 1) {
        family = AF_INET;
        peer4->sin_family = AF_INET;
        peer4->sin_port = htons(static_cast<uint16_t>(port));
        peerLength = sizeof(*peer4);
    } else {
        auto *peer6 = reinterpret_cast<sockaddr_in6 *>(&peer);
        if (inet_pton(AF_INET6, address.c_str(), &peer6->sin6_addr) == 1) {
            family = AF_INET6;
            peer6->sin6_family = AF_INET6;
            peer6->sin6_port = htons(static_cast<uint16_t>(port));
            peerLength = sizeof(*peer6);
        }
    }
    if (family == AF_UNSPEC) {
        return MakeString(env, "pass=false|error=invalid-address");
    }
    int fd = socket(family, SOCK_DGRAM, 0);
    if (fd < 0) {
        return MakeString(env, "pass=false|error=socket");
    }
    if (connect(fd, reinterpret_cast<sockaddr *>(&peer), peerLength) != 0) {
        close(fd);
        return MakeString(env, "pass=false|error=connect");
    }
    ssize_t sent = send(fd, request.data(), request.size(), 0);
    if (sent != static_cast<ssize_t>(request.size())) {
        close(fd);
        return MakeString(env, "pass=false|error=send");
    }
    pollfd event = {fd, POLLIN, 0};
    int polled;
    do {
        polled = poll(&event, 1, timeoutMs);
    } while (polled < 0 && errno == EINTR);
    if (polled <= 0 || (event.revents & POLLIN) == 0) {
        close(fd);
        return MakeString(env, polled == 0 ? "pass=false|error=timeout" : "pass=false|error=poll");
    }
    std::vector<char> response(request.size() + 1, '\0');
    ssize_t received;
    do {
        received = recv(fd, response.data(), response.size(), 0);
    } while (received < 0 && errno == EINTR);
    close(fd);
    if (received != static_cast<ssize_t>(request.size()) ||
        std::memcmp(response.data(), request.data(), request.size()) != 0) {
        return MakeString(env, "pass=false|error=payload-mismatch");
    }
    return MakeString(env, "pass=true|bytes=" + std::to_string(request.size()));
}

napi_value WireGuardCoreIdentity(napi_env env, napi_callback_info info)
{
    (void)info;
    std::vector<char> buffer(1024, '\0');
    if (TsnetGetWireGuardIdentity(buffer.data(), buffer.size()) != 0) {
        return MakeString(env, std::string());
    }
    return MakeString(env, std::string(buffer.data()));
}

napi_value WireGuardGenerateKeyPair(napi_env env, napi_callback_info info)
{
    (void)info;
    std::vector<char> privateKey(64, '\0');
    std::vector<char> publicKey(64, '\0');
    int resultCode = TsnetWireGuardGenerateKeyPair(
        privateKey.data(), privateKey.size(), publicKey.data(), publicKey.size());
    if (resultCode != 0) {
        OH_LOG_ERROR(LOG_APP, "WIREGUARD_KEYGEN_FAIL code=%{public}d", resultCode);
        std::fill(privateKey.begin(), privateKey.end(), '\0');
        napi_throw_error(env, nullptr, "failed to generate WireGuard key pair");
        return nullptr;
    }
    std::string encoded = std::string(privateKey.data()) + "|" + publicKey.data();
    napi_value result = MakeString(env, encoded);
    std::fill(privateKey.begin(), privateKey.end(), '\0');
    std::fill(encoded.begin(), encoded.end(), '\0');
    return result;
}

napi_value WireGuardStart(napi_env env, napi_callback_info info)
{
    size_t argc = 8;
    napi_value args[8] = {nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr};
    int32_t tunFd = -1;
    int32_t mtu = 0;
    int32_t keepalive = 0;
    std::string privateKey;
    std::string peerPublicKey;
    std::string presharedKey;
    std::string endpoint;
    std::string allowedIPs;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 8 ||
        napi_get_value_int32(env, args[0], &tunFd) != napi_ok ||
        napi_get_value_int32(env, args[1], &mtu) != napi_ok ||
        !ReadString(env, args[2], privateKey) || !ReadString(env, args[3], peerPublicKey) ||
        !ReadString(env, args[4], presharedKey) || !ReadString(env, args[5], endpoint) ||
        !ReadString(env, args[6], allowedIPs) || napi_get_value_int32(env, args[7], &keepalive) != napi_ok) {
        napi_throw_type_error(env, nullptr, "wireGuardStart expects fd, mtu, keys, endpoint, AllowedIPs and keepalive");
        return nullptr;
    }
    std::vector<char> result(2048, '\0');
    TsnetWireGuardStart(tunFd, mtu, const_cast<char *>(privateKey.c_str()),
        const_cast<char *>(peerPublicKey.c_str()), const_cast<char *>(presharedKey.c_str()),
        const_cast<char *>(endpoint.c_str()), const_cast<char *>(allowedIPs.c_str()), keepalive,
        result.data(), result.size());
    std::fill(privateKey.begin(), privateKey.end(), '\0');
    std::fill(presharedKey.begin(), presharedKey.end(), '\0');
    return MakeString(env, std::string(result.data()));
}

napi_value WireGuardStatus(napi_env env, napi_callback_info info)
{
    (void)info;
    std::vector<char> result(2048, '\0');
    TsnetWireGuardStatus(result.data(), result.size());
    return MakeString(env, std::string(result.data()));
}

napi_value WireGuardStop(napi_env env, napi_callback_info info)
{
    (void)info;
    napi_value result = nullptr;
    napi_get_boolean(env, TsnetWireGuardStop() == 0, &result);
    return result;
}

// G0 多隧道探针只返回白名单状态；临时配置缓冲离开 Native 前擦除。
napi_value WireGuardMultiProbeStart(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value args[3] = {};
    int32_t fd = -1;
    int32_t mtu = 0;
    std::string configuration;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3 ||
        napi_get_value_int32(env, args[0], &fd) != napi_ok ||
        napi_get_value_int32(env, args[1], &mtu) != napi_ok || !ReadString(env, args[2], configuration)) {
        napi_throw_type_error(env, nullptr, "wireGuardMultiProbeStart expects fd, mtu and configuration");
        return nullptr;
    }
    char output[8192] = {};
    char *configurationBytes = configuration.empty() ? nullptr : &configuration[0];
    const int code = configuration.size() <= 65536 ?
        TsnetWireGuardMultiProbeStart(fd, mtu, configurationBytes, output, sizeof(output)) : EINVAL;
    volatile char *secret = configurationBytes;
    for (size_t i = 0; i < configuration.size(); ++i) { secret[i] = 0; }
    if (code != 0) {
        if (output[0] != '\0') {
            return MakeString(env, output);
        }
        return MakeString(env, "{\"running\":false,\"code\":" + std::to_string(code) + "}");
    }
    return MakeString(env, output);
}

// 快照不含完整 IpcGet、私钥或原始配置。
napi_value WireGuardMultiProbeStatus(napi_env env, napi_callback_info info)
{
    (void)info;
    char output[8192] = {};
    if (TsnetWireGuardMultiProbeStatus(output, sizeof(output)) != 0) {
        return MakeString(env, "{\"running\":false,\"failed\":true,\"tunnels\":[]}");
    }
    return MakeString(env, output);
}

// 停止只释放探针所持 TUN 副本，原 fd 由 Extension runtime 释放。
napi_value WireGuardMultiProbeStop(napi_env env, napi_callback_info info)
{
    (void)info;
    napi_value result = nullptr;
    napi_get_boolean(env, TsnetWireGuardMultiProbeStop() == 0, &result);
    return result;
}

// 产品多隧道会话：与探针共用 mux/NAT 运行时，输入输出均为版本化白名单。
napi_value WireGuardSessionStart(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value args[3] = {};
    int32_t fd = -1;
    int32_t mtu = 0;
    std::string configuration;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3 ||
        napi_get_value_int32(env, args[0], &fd) != napi_ok ||
        napi_get_value_int32(env, args[1], &mtu) != napi_ok || !ReadString(env, args[2], configuration)) {
        napi_throw_type_error(env, nullptr, "wireGuardSessionStart expects fd, mtu and configuration");
        return nullptr;
    }
    char output[16384] = {};
    char *configurationBytes = configuration.empty() ? nullptr : &configuration[0];
    const int code = configuration.size() <= 65536 ?
        TsnetWireGuardSessionStart(fd, mtu, configurationBytes, output, sizeof(output)) : EINVAL;
    volatile char *secret = configurationBytes;
    for (size_t i = 0; i < configuration.size(); ++i) { secret[i] = 0; }
    if (code != 0) {
        // 核心失败时已在 output 写入白名单失败 JSON（含 codeName 与 error）；
        // 旧核心未写时回退到原 canned JSON，保持向后兼容。
        if (output[0] != '\0') {
            return MakeString(env, output);
        }
        return MakeString(env, "{\"abi\":3,\"running\":false,\"summary\":\"stopped\",\"tunnels\":[],\"code\":" +
            std::to_string(code) + ",\"codeName\":\"" + ErrnoName(code) + "\"}");
    }
    return MakeString(env, output);
}

// 会话快照不含完整 IpcGet、私钥、PSK 或原始配置。
napi_value WireGuardSessionStatus(napi_env env, napi_callback_info info)
{
    (void)info;
    char output[16384] = {};
    if (TsnetWireGuardSessionStatus(output, sizeof(output)) != 0) {
        return MakeString(env, "{\"abi\":3,\"running\":false,\"failed\":true,\"summary\":\"stopped\",\"tunnels\":[]}");
    }
    return MakeString(env, output);
}

// 停止只释放会话所持 TUN 副本，原 fd 由 Extension runtime 释放。
napi_value WireGuardSessionStop(napi_env env, napi_callback_info info)
{
    (void)info;
    napi_value result = nullptr;
    napi_get_boolean(env, TsnetWireGuardSessionStop() == 0, &result);
    return result;
}

}

void RegisterWireGuardExports(napi_env env, napi_value exports)
{
    napi_property_descriptor descriptors[] = {
        {"wireGuardUdpProbe", nullptr, WireGuardUdpProbe, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"wireGuardUdpExchange", nullptr, WireGuardUdpExchange, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"wireGuardCoreIdentity", nullptr, WireGuardCoreIdentity, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"wireGuardGenerateKeyPair", nullptr, WireGuardGenerateKeyPair, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"wireGuardStart", nullptr, WireGuardStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"wireGuardStatus", nullptr, WireGuardStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"wireGuardStop", nullptr, WireGuardStop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"wireGuardMultiProbeStart", nullptr, WireGuardMultiProbeStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"wireGuardMultiProbeStatus", nullptr, WireGuardMultiProbeStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"wireGuardMultiProbeStop", nullptr, WireGuardMultiProbeStop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"wireGuardSessionStart", nullptr, WireGuardSessionStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"wireGuardSessionStatus", nullptr, WireGuardSessionStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"wireGuardSessionStop", nullptr, WireGuardSessionStop, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(descriptors) / sizeof(descriptors[0]), descriptors);
}
