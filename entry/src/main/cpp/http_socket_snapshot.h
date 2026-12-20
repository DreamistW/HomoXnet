#pragma once

#include <arpa/inet.h>
#include <dirent.h>
#include <fcntl.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cstdlib>
#include <string>
#include <vector>

inline std::string TcpSocketState(int socketFd)
{
    const int fd = fcntl(socketFd, F_DUPFD_CLOEXEC, 0);
    if (fd < 0) { return "result=unavailable"; }
    tcp_info info = {};
    socklen_t infoSize = sizeof(info);
    uint32_t mark = 0;
    socklen_t markSize = sizeof(mark);
    const int markResult = getsockopt(fd, SOL_SOCKET, SO_MARK, &mark, &markSize);
    struct stat identity = {};
    std::string output = "result=unavailable";
    if (fstat(fd, &identity) == 0 && getsockopt(fd, IPPROTO_TCP, TCP_INFO, &info, &infoSize) == 0) {
        output = "inode=" + std::to_string(identity.st_ino) + "|state=" + std::to_string(info.tcpi_state) +
            "|mark=" + (markResult == 0 ? std::to_string(mark) : "unavailable") +
            "|unacked=" + std::to_string(info.tcpi_unacked) + "|retrans=" + std::to_string(info.tcpi_total_retrans);
    }
    close(fd);
    return output;
}

// Read only metadata for this process's sockets to the probe's observed IPs.
// Never read payloads or SO_ERROR (which would consume the pending error).
inline std::string HttpSocketSnapshot(const std::string &allowlist)
{
    if (allowlist.empty() || allowlist.size() > 4096) { return "result=invalid-targets"; }
    std::vector<std::string> targets;
    size_t offset = 0;
    while (offset < allowlist.size() && targets.size() < 64) {
        const size_t end = allowlist.find(',', offset);
        const std::string address = allowlist.substr(offset, end == std::string::npos ? end : end - offset);
        unsigned char binary[16];
        char canonical[INET6_ADDRSTRLEN] = {};
        const int family = address.find(':') == std::string::npos ? AF_INET : AF_INET6;
        if (inet_pton(family, address.c_str(), binary) != 1) { return "result=invalid-targets"; }
        inet_ntop(family, binary, canonical, sizeof(canonical));
        targets.emplace_back(canonical);
        if (end == std::string::npos) { break; }
        offset = end + 1;
    }
    DIR *directory = opendir("/proc/self/fd");
    if (directory == nullptr) { return "result=unavailable"; }
    std::string output;
    int inspected = 0;
    int matched = 0;
    dirent *entry = nullptr;
    while ((entry = readdir(directory)) != nullptr && inspected++ < 2048 && matched < 32) {
        char *end = nullptr;
        const long original = std::strtol(entry->d_name, &end, 10);
        if (end == entry->d_name || *end != '\0' || original < 0 || original > 1048576 || original == dirfd(directory)) {
            continue;
        }
        // Hold a duplicate while sampling; concurrent HTTP close/reuse cannot
        // cause the local/remote/state fields to refer to different sockets.
        const int fd = fcntl(static_cast<int>(original), F_DUPFD_CLOEXEC, 0);
        if (fd < 0) { continue; }
        sockaddr_storage peer = {}, local = {};
        socklen_t peerSize = sizeof(peer), localSize = sizeof(local);
        char remote[INET6_ADDRSTRLEN] = {}, source[INET6_ADDRSTRLEN] = {};
        unsigned port = 0;
        bool allowed = false;
        if (getpeername(fd, reinterpret_cast<sockaddr *>(&peer), &peerSize) == 0 &&
            getsockname(fd, reinterpret_cast<sockaddr *>(&local), &localSize) == 0) {
            if (peer.ss_family == AF_INET && local.ss_family == AF_INET) {
                auto *p = reinterpret_cast<sockaddr_in *>(&peer);
                inet_ntop(AF_INET, &p->sin_addr, remote, sizeof(remote));
                inet_ntop(AF_INET, &reinterpret_cast<sockaddr_in *>(&local)->sin_addr, source, sizeof(source));
                port = ntohs(p->sin_port);
            } else if (peer.ss_family == AF_INET6 && local.ss_family == AF_INET6) {
                auto *p = reinterpret_cast<sockaddr_in6 *>(&peer);
                inet_ntop(AF_INET6, &p->sin6_addr, remote, sizeof(remote));
                inet_ntop(AF_INET6, &reinterpret_cast<sockaddr_in6 *>(&local)->sin6_addr, source, sizeof(source));
                port = ntohs(p->sin6_port);
            }
            for (const auto &target : targets) { if (target == remote) { allowed = true; break; } }
        }
        tcp_info info = {};
        socklen_t infoSize = sizeof(info);
        struct stat identity = {};
        if (allowed && (port == 80 || port == 443) && fstat(fd, &identity) == 0 &&
            getsockopt(fd, IPPROTO_TCP, TCP_INFO, &info, &infoSize) == 0) {
            if (!output.empty()) { output += '\n'; }
            output += "inode=" + std::to_string(identity.st_ino) + "|local=" + source + "|remote=" + remote +
                "|port=" + std::to_string(port) + "|state=" + std::to_string(info.tcpi_state) +
                "|unacked=" + std::to_string(info.tcpi_unacked) + "|retrans=" + std::to_string(info.tcpi_total_retrans);
            ++matched;
        }
        close(fd);
    }
    closedir(directory);
    return output.empty() ? "result=no-matching-connected-sockets" : output;
}
