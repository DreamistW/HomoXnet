#include "napi_taildrop.h"

#include "libvpncore.h"
#include "napi_shared.h"
#include <hilog/log.h>

#include <cerrno>
#include <chrono>
#include <cstdint>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <unistd.h>
#include <utility>
#include <vector>

namespace {

// 展示名与内部 basename 的上限不同：内部 basename 由上游按
// "展示名.StableNodeID.partial" 生成，可能更长。
constexpr size_t kMaxNameBytes = 255;
constexpr size_t kMaxStoredNameBytes = 512;
constexpr size_t kMaxOpIdBytes = 96;
constexpr size_t kListBufferBytes = 256 * 1024;
constexpr size_t kErrorBufferBytes = 1024;

// 进行中操作登记：opKey -> 入队时绑定的 server 句柄。
// 句柄在这里固定，worker 与取消都不再按 profileId 重新解析，
// 因此会话重挂后不会把旧操作投到新句柄。
std::mutex gTaildropActiveMutex;
std::map<std::string, int> gTaildropActiveServers;

std::string OpKey(const std::string &profileId, const std::string &opId)
{
    return profileId + '\x1f' + opId;
}

bool HasOnlyTokenChars(const std::string &value)
{
    if (value.empty() || value.size() > kMaxOpIdBytes) {
        return false;
    }
    for (size_t index = 0; index < value.size(); ++index) {
        const unsigned char ch = static_cast<unsigned char>(value[index]);
        const bool allowed = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
            (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.';
        if (!allowed) {
            return false;
        }
    }
    return true;
}

// 展示名：发送给对端时使用，必须单段且不超过 255 字节。
bool IsValidTaildropName(const std::string &name)
{
    return !name.empty() && name.size() <= kMaxNameBytes &&
        name != "." && name != ".." && name.find('/') == std::string::npos &&
        name.find('\\') == std::string::npos && name.find('\0') == std::string::npos;
}

// 内部 basename：只用作文档箱键，长度上限放宽但仍拒绝路径分隔符与 NUL。
bool IsValidTaildropStoredName(const std::string &name)
{
    return !name.empty() && name.size() <= kMaxStoredNameBytes &&
        name != "." && name != ".." && name.find('/') == std::string::npos &&
        name.find('\\') == std::string::npos && name.find('\0') == std::string::npos;
}

// 终态文案固定：取消一律是 "Taildrop transfer cancelled" + code ECANCELED，
// 产品侧据此判定取消；其余失败使用核心返回文本与 errno 名。
constexpr const char *kCancelledMessage = "Taildrop transfer cancelled";

void RejectWithCode(napi_env env, napi_deferred deferred, const std::string &message, const char *code)
{
    napi_value text = MakeString(env, message);
    napi_value error = nullptr;
    napi_create_error(env, nullptr, text, &error);
    napi_value codeValue = MakeString(env, code);
    napi_set_named_property(env, error, "code", codeValue);
    napi_reject_deferred(env, deferred, error);
}

const char *ErrnoName(int result)
{
    switch (result) {
        case ECANCELED: return "ECANCELED";
        case ENOENT: return "ENOENT";
        case EBUSY: return "EBUSY";
        case EINVAL: return "EINVAL";
        case EBADF: return "EBADF";
        case ENODEV: return "ENODEV";
        case ERANGE: return "ERANGE";
        case EAGAIN: return "EAGAIN";
        case EEXIST: return "EEXIST";
        case ENOMEM: return "ENOMEM";
        default: return "EIO";
    }
}

void RejectTaildrop(napi_env env, napi_deferred deferred, int result, const std::string &detail)
{
    if (result == ECANCELED) {
        RejectWithCode(env, deferred, kCancelledMessage, "ECANCELED");
        return;
    }
    const std::string message = detail.empty() ?
        std::string("Taildrop failed with code ") + std::to_string(result) : detail;
    RejectWithCode(env, deferred, message, ErrnoName(result));
}

enum class TaildropJobKind { List, Send, Receive, Ack };

struct TaildropJob {
    napi_env env = nullptr;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    TaildropJobKind kind = TaildropJobKind::List;
    std::string profileId;
    // 调用方提供的稳定操作 ID（send/cancel 配对使用）。
    std::string opId;
    // 收件标识（list 输出的 id），receive/ack 使用。
    std::string receiveId;
    // 核心侧独占登记键：send/receive 用调用方 opId，list/ack 用内部序号。
    std::string coreOpId;
    std::string target;
    // name：send 为展示名；receive/ack 为收件箱内部 basename。
    std::string name;
    // fd 在入队前同步 dup，worker 使用后由 Complete 关闭。
    int ownedFd = -1;
    int64_t size = 0;
    bool inbox = false;
    // 入队时在 gTailnetMutex 内绑定的确切 server。
    int server = -1;
    // 是否注册了活动登记（取消与生命周期排空依赖它）。
    bool registered = false;
    int result = 0;
    std::string output;
    std::string detail;
};

int LockedProfileServer(const std::string &profileId)
{
    std::lock_guard<std::mutex> lock(gTailnetMutex);
    return FindTailnetMuxServer(profileId);
}

// 在生命周期锁内绑定句柄并登记；返回 false 表示同键操作已存在。
bool BindActive(const std::string &profileId, const std::string &opId, int server)
{
    std::lock_guard<std::mutex> lock(gTaildropActiveMutex);
    return gTaildropActiveServers.emplace(OpKey(profileId, opId), server).second;
}

void UnbindActive(const std::string &profileId, const std::string &opId)
{
    std::lock_guard<std::mutex> lock(gTaildropActiveMutex);
    gTaildropActiveServers.erase(OpKey(profileId, opId));
}

// 查询已绑定句柄；未登记返回 -1。取消与生命周期排空用它取确切 server。
int FindActiveServer(const std::string &profileId, const std::string &opId)
{
    std::lock_guard<std::mutex> lock(gTaildropActiveMutex);
    const auto found = gTaildropActiveServers.find(OpKey(profileId, opId));
    return found == gTaildropActiveServers.end() ? -1 : found->second;
}

std::vector<std::pair<std::string, int>> SnapshotActiveForProfile(const std::string &profileId)
{
    std::vector<std::pair<std::string, int>> result;
    std::lock_guard<std::mutex> lock(gTaildropActiveMutex);
    const std::string prefix = profileId + '\x1f';
    for (const auto &entry : gTaildropActiveServers) {
        if (entry.first.compare(0, prefix.size(), prefix) == 0) {
            result.emplace_back(entry.first.substr(prefix.size()), entry.second);
        }
    }
    return result;
}

// 为 list/ack 生成进程内唯一登记键，避免同档案并发调用互相占位。
std::string NextInternalOpId(const char *prefix)
{
    static std::mutex sequenceMutex;
    static uint64_t sequence = 0;
    std::lock_guard<std::mutex> lock(sequenceMutex);
    return std::string(prefix) + "-" + std::to_string(++sequence);
}

bool ReadProfileId(napi_env env, napi_value value, std::string &profileId)
{
    return ReadString(env, value, profileId) && IsValidTailnetMuxProfileId(profileId);
}

} // namespace

// 生命周期路径（detach/stop）在持有 gTailnetMutex 时调用：取消该档案全部
// 操作，并有界等待它们退出，避免关闭 server 时仍有 TLS 写入。
//
// Go 侧的取消令牌由 Native 在入队阶段（同一把生命周期锁内）预留，
// 因此这里发出的取消一定能命中，包括“已入队、worker 尚未开始”的操作。
void CancelTaildropTransfersForProfile(const std::string &profileId)
{
    const std::vector<std::pair<std::string, int>> active = SnapshotActiveForProfile(profileId);
    if (active.empty()) {
        return;
    }
    for (const auto &entry : active) {
        std::string mutableId = entry.first;
        char errorBuffer[kErrorBufferBytes] = {};
        TsnetTaildropCancel(entry.second, &mutableId[0], errorBuffer, sizeof(errorBuffer));
    }
    // 有界等待：worker 完成回调不加 gTailnetMutex，因此这里不会被自己阻塞。
    constexpr int kMaxWaitMs = 3000;
    constexpr int kStepMs = 20;
    for (int waited = 0; waited < kMaxWaitMs; waited += kStepMs) {
        if (SnapshotActiveForProfile(profileId).empty()) {
            return;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(kStepMs));
    }
    OH_LOG_Print(LOG_APP, LOG_WARN, 0, "TailnetProduct",
        "TAILDROP_STATE|stage=cancel-timeout|profile=%{public}s", profileId.c_str());
}

namespace {

// 入队前完成参数校验之后的绑定：同步 dup fd、锁内绑定句柄、登记、Go 令牌预留。
//
// 四个步骤都在 gTailnetMutex 内完成，与 detach/stop 互斥：一旦登记成功，
// 随后的取消必然能找到该操作及其确切句柄，不存在空窗。
// 失败时回滚已做的登记与 fd。
bool PrepareTaildropJob(napi_env env, TaildropJob *job, bool needsFd, const std::string &opId)
{
    if (needsFd) {
        const int duplicate = dup(job->ownedFd);
        if (duplicate < 0) {
            napi_throw_error(env, nullptr, "Taildrop file descriptor is not usable");
            return false;
        }
        job->ownedFd = duplicate;
    }
    std::string failure;
    {
        std::lock_guard<std::mutex> lock(gTailnetMutex);
        job->server = FindTailnetMuxServer(job->profileId);
        if (job->server < 0) {
            failure = "Taildrop profile is not started";
        } else if (!BindActive(job->profileId, opId, job->server)) {
            failure = "Taildrop operation ID is already in use";
        } else {
            job->registered = true;
            char errorBuffer[kErrorBufferBytes] = {};
            std::string mutableId = opId;
            // 预留 Go 取消令牌：此后任意线程的 cancel 都能中断该操作。
            if (TsnetTaildropReserve(job->server, &mutableId[0],
                errorBuffer, sizeof(errorBuffer)) != 0) {
                UnbindActive(job->profileId, opId);
                job->registered = false;
                failure = errorBuffer[0] == '\0' ?
                    "Taildrop operation ID is already in use" : errorBuffer;
            }
        }
    }
    if (!failure.empty()) {
        if (needsFd && job->ownedFd >= 0) {
            close(job->ownedFd);
            job->ownedFd = -1;
        }
        napi_throw_error(env, nullptr, failure.c_str());
        return false;
    }
    job->coreOpId = opId;
    return true;
}

// 释放登记与预留令牌。worker 完成回调与入队失败共用。
// 不获取 gTailnetMutex：该锁可能正被 detach/stop 的有界排空持有，
// 而排空又在等本登记消失；这里只瞬时触碰活动登记表。
void ReleaseTaildropJob(TaildropJob *job)
{
    if (job->registered) {
        std::string mutableId = job->coreOpId;
        TsnetTaildropRelease(job->server, &mutableId[0]);
        UnbindActive(job->profileId, job->coreOpId);
        job->registered = false;
    }
    if (job->ownedFd >= 0) {
        close(job->ownedFd);
        job->ownedFd = -1;
    }
}

void ExecuteTaildropJob(napi_env, void *data)
{
    auto *job = static_cast<TaildropJob *>(data);
    // 使用入队时绑定的句柄；会话已重建时核心返回 EBADF，不会误投新会话。
    if (job->server < 0) {
        job->result = EBADF;
        job->detail = "Taildrop profile is not started";
        return;
    }
    char errorBuffer[kErrorBufferBytes] = {};
    const size_t errorSize = sizeof(errorBuffer);
    if (job->kind == TaildropJobKind::List) {
        std::vector<char> buffer(kListBufferBytes, '\0');
        job->result = TsnetTaildropListJSON(job->server, job->inbox ? 1 : 0, &job->coreOpId[0],
            buffer.data(), buffer.size(), errorBuffer, errorSize);
        if (job->result == 0) {
            job->output = buffer.data();
        }
    } else if (job->kind == TaildropJobKind::Send) {
        job->result = TsnetTaildropSend(job->server, &job->coreOpId[0], &job->target[0],
            &job->name[0], job->ownedFd, job->size, errorBuffer, errorSize);
    } else if (job->kind == TaildropJobKind::Receive) {
        job->result = TsnetTaildropReceive(job->server, &job->receiveId[0], &job->name[0],
            job->ownedFd, errorBuffer, errorSize);
    } else {
        job->result = TsnetTaildropAck(job->server, &job->receiveId[0], &job->name[0],
            &job->coreOpId[0], errorBuffer, errorSize);
    }
    if (job->result != 0) {
        job->detail = errorBuffer;
    }
    // 在 worker 线程释放登记与 Go 令牌：JS 线程可能正阻塞在 detach/stop 的
    // 有界排空里等待本登记消失，若留到 Complete 回调才释放会必然等满超时。
    ReleaseTaildropJob(job);
}

void CompleteTaildropJob(napi_env env, napi_status status, void *data)
{
    auto *job = static_cast<TaildropJob *>(data);
    ReleaseTaildropJob(job);
    if (status != napi_ok) {
        RejectWithCode(env, job->deferred, "Taildrop worker failed", "EIO");
    } else if (job->result != 0) {
        RejectTaildrop(env, job->deferred, job->result, job->detail);
    } else if (job->kind == TaildropJobKind::List) {
        napi_resolve_deferred(env, job->deferred, MakeString(env, job->output));
    } else {
        napi_value undefined = nullptr;
        napi_get_undefined(env, &undefined);
        napi_resolve_deferred(env, job->deferred, undefined);
    }
    if (job->work != nullptr) {
        napi_delete_async_work(env, job->work);
    }
    delete job;
}

napi_value QueueTaildropJob(napi_env env, TaildropJob *job, const char *resourceName)
{
    napi_value promise = nullptr;
    if (napi_create_promise(env, &job->deferred, &promise) != napi_ok) {
        ReleaseTaildropJob(job);
        delete job;
        napi_throw_error(env, nullptr, "Taildrop promise creation failed");
        return nullptr;
    }
    napi_value resource = MakeString(env, resourceName);
    if (resource == nullptr || napi_create_async_work(env, nullptr, resource, ExecuteTaildropJob,
        CompleteTaildropJob, job, &job->work) != napi_ok) {
        ReleaseTaildropJob(job);
        RejectWithCode(env, job->deferred, "Taildrop worker creation failed", "EIO");
        delete job;
        return promise;
    }
    if (napi_queue_async_work(env, job->work) != napi_ok) {
        napi_delete_async_work(env, job->work);
        job->work = nullptr;
        ReleaseTaildropJob(job);
        RejectWithCode(env, job->deferred, "Taildrop worker queue failed", "EIO");
        delete job;
    }
    return promise;
}

} // namespace

// taildropList(profileId, inbox) -> Promise<string>
// inbox=false: {"kind":"targets","peers":[{id,name,dnsName,ipv4,online,canReceive}]}
//   列出该账号全部节点，canReceive 表示对端是否在 Taildrop 目标集合内。
// inbox=true: {"kind":"inbox","files":[{id,storedName,name,size,originKnown,origin,originId,receivedAt}]}
//   storedName 是内部 basename（receive/ack 唯一 I/O 键），name 是展示名。
//   originKnown=false 表示来源未知，此时 origin/originId 为空，产品侧必须显示
//   “未知来源”而不是账号名。
static napi_value TaildropList(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {};
    auto *job = new TaildropJob();
    job->env = env;
    job->kind = TaildropJobKind::List;
    bool inbox = false;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2 ||
        !ReadProfileId(env, args[0], job->profileId) ||
        napi_get_value_bool(env, args[1], &inbox) != napi_ok) {
        delete job;
        napi_throw_type_error(env, nullptr, "taildropList expects profileId and inbox flag");
        return nullptr;
    }
    job->inbox = inbox;
    if (!PrepareTaildropJob(env, job, false, NextInternalOpId("list"))) {
        delete job;
        return nullptr;
    }
    return QueueTaildropJob(env, job, "taildropList");
}

// taildropSend(profileId, transferId, target, name, fd, size) -> Promise<void>
static napi_value TaildropSend(napi_env env, napi_callback_info info)
{
    size_t argc = 6;
    napi_value args[6] = {};
    auto *job = new TaildropJob();
    job->env = env;
    job->kind = TaildropJobKind::Send;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 6 ||
        !ReadProfileId(env, args[0], job->profileId) ||
        !ReadString(env, args[1], job->opId) || !HasOnlyTokenChars(job->opId) ||
        !ReadString(env, args[2], job->target) || job->target.empty() ||
        !ReadString(env, args[3], job->name) || !IsValidTaildropName(job->name) ||
        napi_get_value_int32(env, args[4], &job->ownedFd) != napi_ok || job->ownedFd < 0 ||
        napi_get_value_int64(env, args[5], &job->size) != napi_ok || job->size < 0) {
        delete job;
        napi_throw_type_error(env, nullptr,
            "taildropSend expects profileId, transferId, target, name, fd and size");
        return nullptr;
    }
    if (!PrepareTaildropJob(env, job, true, job->opId)) {
        delete job;
        return nullptr;
    }
    return QueueTaildropJob(env, job, "taildropSend");
}

// taildropCancel(profileId, transferId) -> Promise<void>
// 取消通过 Go 侧令牌生效，可中断已入队但尚未开始的操作。
// 未知或已结束的操作以 ENOENT 拒绝，调用方按幂等处理。
static napi_value TaildropCancel(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {};
    std::string profileId;
    std::string opId;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2 ||
        !ReadProfileId(env, args[0], profileId) ||
        !ReadString(env, args[1], opId) || !HasOnlyTokenChars(opId)) {
        napi_throw_type_error(env, nullptr, "taildropCancel expects profileId and transferId");
        return nullptr;
    }
    napi_deferred deferred = nullptr;
    napi_value promise = nullptr;
    if (napi_create_promise(env, &deferred, &promise) != napi_ok) {
        napi_throw_error(env, nullptr, "Taildrop cancel promise failed");
        return nullptr;
    }
    // 优先使用已绑定句柄，避免在 JS 线程等待生命周期锁（detach 可能持锁数秒）。
    int server = FindActiveServer(profileId, opId);
    if (server < 0) {
        server = LockedProfileServer(profileId);
    }
    if (server < 0) {
        RejectWithCode(env, deferred, "Taildrop profile is not started", "EBADF");
        return promise;
    }
    char errorBuffer[kErrorBufferBytes] = {};
    std::string mutableId = opId;
    const int result = TsnetTaildropCancel(server, &mutableId[0], errorBuffer, sizeof(errorBuffer));
    if (result == 0) {
        napi_value undefined = nullptr;
        napi_get_undefined(env, &undefined);
        napi_resolve_deferred(env, deferred, undefined);
        return promise;
    }
    RejectWithCode(env, deferred,
        result == ENOENT ? std::string("Taildrop operation is not active") :
            (errorBuffer[0] == '\0' ? std::string("Taildrop cancel failed") : std::string(errorBuffer)),
        ErrnoName(result));
    return promise;
}

// taildropReceive(profileId, receiveId, storedName, fd) -> Promise<void>
// storedName 是 taildropList inbox 条目的内部 basename；展示名不用于 I/O。
// 只导出到 fd，不删除收件箱原件；产品侧持久化完成后调用 taildropAck。
static napi_value TaildropReceive(napi_env env, napi_callback_info info)
{
    size_t argc = 4;
    napi_value args[4] = {};
    auto *job = new TaildropJob();
    job->env = env;
    job->kind = TaildropJobKind::Receive;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 4 ||
        !ReadProfileId(env, args[0], job->profileId) ||
        !ReadString(env, args[1], job->receiveId) || !HasOnlyTokenChars(job->receiveId) ||
        !ReadString(env, args[2], job->name) || !IsValidTaildropStoredName(job->name) ||
        napi_get_value_int32(env, args[3], &job->ownedFd) != napi_ok || job->ownedFd < 0) {
        delete job;
        napi_throw_type_error(env, nullptr,
            "taildropReceive expects profileId, receiveId, storedName and fd");
        return nullptr;
    }
    // receiveId 同时作为核心登记键，使 taildropCancel(profileId, receiveId) 可中断导出。
    if (!PrepareTaildropJob(env, job, true, job->receiveId)) {
        delete job;
        return nullptr;
    }
    return QueueTaildropJob(env, job, "taildropReceive");
}

// taildropAck(profileId, receiveId, storedName) -> Promise<void>
// storedName 来自 taildropList 的 inbox 条目；同名重发不会误删新条目。
static napi_value TaildropAck(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value args[3] = {};
    auto *job = new TaildropJob();
    job->env = env;
    job->kind = TaildropJobKind::Ack;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3 ||
        !ReadProfileId(env, args[0], job->profileId) ||
        !ReadString(env, args[1], job->receiveId) || !HasOnlyTokenChars(job->receiveId) ||
        !ReadString(env, args[2], job->name) || !IsValidTaildropStoredName(job->name)) {
        delete job;
        napi_throw_type_error(env, nullptr, "taildropAck expects profileId, receiveId and storedName");
        return nullptr;
    }
    if (!PrepareTaildropJob(env, job, false, NextInternalOpId("ack"))) {
        delete job;
        return nullptr;
    }
    return QueueTaildropJob(env, job, "taildropAck");
}

void RegisterTaildropExports(napi_env env, napi_value exports)
{
    napi_property_descriptor descriptors[] = {
        {"taildropList", nullptr, TaildropList, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"taildropSend", nullptr, TaildropSend, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"taildropCancel", nullptr, TaildropCancel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"taildropReceive", nullptr, TaildropReceive, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"taildropAck", nullptr, TaildropAck, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(descriptors) / sizeof(descriptors[0]), descriptors);
}
