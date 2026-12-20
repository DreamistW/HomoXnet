#ifndef HOMOXNET_NAPI_DNS_WIRE_H
#define HOMOXNET_NAPI_DNS_WIRE_H

// DNS 报文编解码纯逻辑层：RFC 1035 名称编解码、压缩指针展开、
// A/AAAA 记录格式化与响应摘要。不触碰 NAPI、互斥锁或 tsnet 句柄，
// 供 napi_init.cpp 的 UDP/TCP 系统解析探针复用。
#include <arpa/inet.h>
#include <cstdint>
#include <netinet/in.h>
#include <string>
#include <vector>

namespace homoxnet {

// rcode 数值转 RFC 1035 记忆名；未知值保留数字便于诊断。
inline std::string DnsRCodeName(int rcode)
{
    switch (rcode) {
        case 0:
            return "NOERROR";
        case 1:
            return "FORMERR";
        case 2:
            return "SERVFAIL";
        case 3:
            return "NXDOMAIN";
        case 4:
            return "NOTIMP";
        case 5:
            return "REFUSED";
        default:
            return "RCODE" + std::to_string(rcode);
    }
}

// 域名编码为 wire 格式标签序列（每段前一字节长度，末尾 0 结束）。
inline bool EncodeDnsName(const std::string &name, std::vector<uint8_t> &out, std::string &error)
{
    size_t index = 0;
    while (index < name.size()) {
        const size_t next = name.find('.', index);
        const size_t end = next == std::string::npos ? name.size() : next;
        const size_t length = end - index;
        if (length == 0 || length > 63) {
            error = "invalid DNS label";
            return false;
        }
        out.push_back(static_cast<uint8_t>(length));
        out.insert(out.end(), name.begin() + static_cast<std::ptrdiff_t>(index),
            name.begin() + static_cast<std::ptrdiff_t>(end));
        if (next == std::string::npos) {
            break;
        }
        index = next + 1;
    }
    out.push_back(0);
    return true;
}

// 解析（含压缩指针跳转）域名；end 输出首个非指针引用的结束偏移。
inline bool DecodeDnsName(const uint8_t *packet, size_t size, size_t offset, std::string &name, size_t &end,
    std::string &error)
{
    name.clear();
    bool jumped = false;
    size_t cursor = offset;
    end = offset;
    int hops = 0;
    while (cursor < size) {
        const uint8_t length = packet[cursor];
        if (length == 0) {
            if (!jumped) {
                end = cursor + 1;
            }
            return true;
        }
        if ((length & 0xC0) == 0xC0) {
            if (cursor + 1 >= size) {
                error = "truncated compression pointer";
                return false;
            }
            const size_t pointer = ((length & 0x3F) << 8) | packet[cursor + 1];
            if (!jumped) {
                end = cursor + 2;
            }
            cursor = pointer;
            jumped = true;
            hops++;
            if (hops > 10) {
                error = "compression loop";
                return false;
            }
            continue;
        }
        cursor++;
        if (cursor + length > size) {
            error = "truncated label";
            return false;
        }
        if (!name.empty()) {
            name.push_back('.');
        }
        name.append(reinterpret_cast<const char *>(packet + cursor), length);
        cursor += length;
        if (!jumped) {
            end = cursor;
        }
    }
    error = "truncated name";
    return false;
}

inline uint16_t ReadDnsU16(const uint8_t *packet, size_t offset)
{
    return static_cast<uint16_t>((packet[offset] << 8) | packet[offset + 1]);
}

inline uint32_t ReadDnsU32(const uint8_t *packet, size_t offset)
{
    return (static_cast<uint32_t>(packet[offset]) << 24) |
        (static_cast<uint32_t>(packet[offset + 1]) << 16) |
        (static_cast<uint32_t>(packet[offset + 2]) << 8) |
        static_cast<uint32_t>(packet[offset + 3]);
}

// A/AAAA rdata 转点分/冒号文本；其他类型仅报告类型号。
inline bool FormatDnsAnswer(const uint8_t *packet, size_t size, size_t offset, uint16_t type, uint16_t rdlength,
    std::string &value, std::string &error)
{
    if (type == 1 && rdlength == 4 && offset + 4 <= size) {
        char text[INET_ADDRSTRLEN] = {0};
        if (inet_ntop(AF_INET, packet + offset, text, sizeof(text)) == nullptr) {
            error = "invalid A rdata";
            return false;
        }
        value = text;
        return true;
    }
    if (type == 28 && rdlength == 16 && offset + 16 <= size) {
        char text[INET6_ADDRSTRLEN] = {0};
        if (inet_ntop(AF_INET6, packet + offset, text, sizeof(text)) == nullptr) {
            error = "invalid AAAA rdata";
            return false;
        }
        value = text;
        return true;
    }
    value = "type=" + std::to_string(type);
    return true;
}

// 解析 DNS 响应并生成 result=ok|rcode=...|answers=...|ttl=... 摘要，
// 附首个 A 记录 answer 与首个 AAAA 记录 ipv6；截断即失败，不猜测。
inline bool SummarizeDnsResponse(const uint8_t *packet, size_t size, std::string &summary, std::string &error)
{
    if (size < 12) {
        error = "truncated DNS response";
        return false;
    }
    const int rcode = packet[3] & 0x0F;
    const uint16_t qdcount = ReadDnsU16(packet, 4);
    const uint16_t ancount = ReadDnsU16(packet, 6);
    size_t offset = 12;
    for (uint16_t index = 0; index < qdcount; index++) {
        std::string qname;
        size_t end = 0;
        if (!DecodeDnsName(packet, size, offset, qname, end, error) || end + 4 > size) {
            if (error.empty()) {
                error = "truncated question";
            }
            return false;
        }
        offset = end + 4;
    }
    uint32_t ttl = 0;
    std::string answer;
    std::string firstIPv6;
    for (uint16_t index = 0; index < ancount; index++) {
        std::string rrName;
        size_t end = 0;
        if (!DecodeDnsName(packet, size, offset, rrName, end, error) || end + 10 > size) {
            if (error.empty()) {
                error = "truncated answer";
            }
            return false;
        }
        const uint16_t type = ReadDnsU16(packet, end);
        const uint32_t recordTtl = ReadDnsU32(packet, end + 4);
        const uint16_t rdlength = ReadDnsU16(packet, end + 8);
        const size_t rdataOffset = end + 10;
        if (rdataOffset + rdlength > size) {
            error = "truncated rdata";
            return false;
        }
        if (index == 0) {
            ttl = recordTtl;
            if (!FormatDnsAnswer(packet, size, rdataOffset, type, rdlength, answer, error)) {
                return false;
            }
        }
        if (type == 28 && rdlength == 16 && firstIPv6.empty()) {
            if (!FormatDnsAnswer(packet, size, rdataOffset, type, rdlength, firstIPv6, error)) {
                return false;
            }
        }
        offset = rdataOffset + rdlength;
    }
    summary = "result=ok|rcode=" + DnsRCodeName(rcode) + "|answers=" + std::to_string(ancount) +
        "|ttl=" + std::to_string(ttl);
    if (!answer.empty()) {
        summary += "|answer=" + answer;
    }
    if (!firstIPv6.empty()) {
        summary += "|ipv6=" + firstIPv6;
    }
    return true;
}

} // namespace homoxnet

#endif // HOMOXNET_NAPI_DNS_WIRE_H
