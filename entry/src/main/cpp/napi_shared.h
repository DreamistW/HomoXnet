#ifndef HOMOXNET_NAPI_SHARED_H
#define HOMOXNET_NAPI_SHARED_H

// NAPI 组合层共享基础设施：字符串工具、tsnet 错误读取、系统 TCP 交换
// 机械与 tsnet 生命周期互斥状态。napi_init.cpp（Tailscale 产品桥）、
// napi_dns_probe.cpp（系统诊断探针）与 napi_wireguard.cpp 共同消费。
#include "napi/native_api.h"

#include <chrono>
#include <cstddef>
#include <mutex>
#include <string>
#include <vector>

// tsnet 生命周期状态：句柄由启动/停止写入，状态读取与 TCP 拨号在
// 持 TailnetMutex 期间消费；启动、关闭与网络操作可能持锁数秒。
extern std::mutex gTailnetMutex;
extern int gTailnetServer;

// 一个 mux 档案及其独立 tsnet server 句柄。
struct TailnetMuxSession {
    std::string profileId;
    int server = -1;
};

// profileId 使用稳定 ASCII token；注册表函数内部加锁，调用核心 API 时仍需持 gTailnetMutex。
// 校验 profileId，拒绝空值、超长值和非 ASCII token 字符。
bool IsValidTailnetMuxProfileId(const std::string &profileId);
// 注册唯一 profileId 与 server 句柄，重复 ID 或无效句柄返回 false。
bool RegisterTailnetMuxProfile(const std::string &profileId, int server);
// 返回指定档案句柄，未注册时返回 -1。
int FindTailnetMuxServer(const std::string &profileId);
// 移除指定档案并返回原句柄；未注册时返回 false。
bool RemoveTailnetMuxProfile(const std::string &profileId, int &server);
// 复制当前注册表，供 stop-all 在锁内依序关闭所有档案。
std::vector<TailnetMuxSession> SnapshotTailnetMuxProfiles();
// 读取档案数量以及一个有效句柄，供 owner gate 和 legacy API 使用。
size_t TailnetMuxProfileCount();
int AnyTailnetMuxServer();
// 完整停止后清空所有 profile→server 映射。
void ClearTailnetMuxProfiles();

// 把 JS 字符串参数读入 std::string；失败返回 false 且不改动 out。
bool ReadString(napi_env env, napi_value value, std::string &out);

// 创建 NAPI 字符串值。
napi_value MakeString(napi_env env, const std::string &value);

// 以 Error 形式拒绝 Promise 并携带脱敏后的消息。
void Reject(napi_env env, napi_deferred deferred, const std::string &message);

// 读取 tsnet 侧字符串（调用方持有 gTailnetMutex 或已知句柄有效）。
std::string ReadTsnetString(int server, int (*reader)(int, char *, size_t));

// 认证链接脱敏：官方登录域 URL 一律替换为 <redacted-auth-url>。
std::string RedactAuthUrls(const std::string &value);

// 读取 tsnet 错误消息并做认证链接脱敏。
std::string ReadTsnetError(int server);

// 系统/Tailnet 两用 TCP 交换的异步工作上下文；systemSocket 区分来源。
struct TcpContext {
    napi_env env = nullptr;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string address;
    std::string payload;
    int timeoutMs = 10000;
    std::string response;
    std::string error;
    bool systemSocket = false;
    std::chrono::steady_clock::time_point startedAt;
};

// 异步 worker：systemSocket 时走系统 socket 直连，否则持锁经 TsnetDial。
void ExecuteTcp(napi_env env, void *data);

// 异步收口：错误拒绝，成功回传响应文本。
void CompleteTcp(napi_env env, napi_status status, void *data);

#endif // HOMOXNET_NAPI_SHARED_H
