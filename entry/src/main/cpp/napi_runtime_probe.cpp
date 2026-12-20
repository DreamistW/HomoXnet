#include "napi_runtime_probe.h"
#include "libvpncore.h"

#include <atomic>
#include <cmath>
#include <cstdint>
#include <new>
#include <string>
#include <thread>
#include <vector>

// 保持源码级 ABI 声明，生成头文件由核心构建入口同步更新。
using GoProbeCallback = uint64_t (*)(uint64_t, uint64_t);
extern "C" int GoRunRuntimeProbe(uint64_t, GoProbeCallback, uint64_t, char *, size_t);
extern "C" int GoProbeEcho(int, uint64_t, char *, char *, char *, char *, size_t);

namespace {
// 所有跨 C 回调只访问此 worker 所有的上下文，不触碰 ArkTS/NAPI。
struct RuntimeProbeContext {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    uint64_t sequence = 0;
    int echoAction = 0;
    std::string address;
    std::string peer;
    std::string token;
    std::atomic<uint32_t> callbacks {0};
    std::string report;
    std::string error;
};

// 回调令牌仅指向仍由 worker 持有的上下文，不对外记录地址。
uint64_t RuntimeCallback(uint64_t token, uint64_t value)
{
    auto *context = reinterpret_cast<RuntimeProbeContext *>(static_cast<uintptr_t>(token));
    context->callbacks.fetch_add(1);
    return value + 1;
}

// 验证外来线程进入 Go，并运行真实 socket、GC 和 Go→C 回调。
void ExecuteRuntimeProbe(napi_env, void *data)
{
    auto *context = static_cast<RuntimeProbeContext *>(data);
    try {
        std::atomic<uint32_t> foreignCalls {0};
        std::vector<std::thread> workers;
        // 四条真实 C++ 线程反复进入 Go，覆盖 c-shared 外来线程的 TLS 初始化。
        try {
            for (int worker = 0; worker < 4; ++worker) {
                workers.emplace_back([&foreignCalls, worker]() {
                    for (int index = 0; index < 64; ++index) {
                        if (GoAdd(worker, index) == worker + index) {
                            foreignCalls.fetch_add(1);
                        }
                    }
                });
            }
        } catch (...) {
            for (auto &worker : workers) { worker.join(); }
            context->error = "foreign-thread-creation-failed";
            return;
        }
        for (auto &worker : workers) { worker.join(); }
        char buffer[8192] = {};
        const auto token = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(context));
        if (GoRunRuntimeProbe(context->sequence, RuntimeCallback, token, buffer, sizeof(buffer)) != 0) {
            context->error = "go-runtime-probe-failed";
            return;
        }
        context->report = "{\"foreignCalls\":" + std::to_string(foreignCalls.load()) +
            ",\"callbacks\":" + std::to_string(context->callbacks.load()) + ",\"runtime\":" + buffer + "}";
    } catch (...) {
        context->error = "native-runtime-probe-failed";
    }
}

// 普通 OS echo 服务由 Go 持有；Native 不创建额外协议或访问账户。
void ExecuteEchoProbe(napi_env, void *data)
{
    auto *context = static_cast<RuntimeProbeContext *>(data);
    char buffer[8192] = {};
    const int code = GoProbeEcho(context->echoAction, context->sequence,
        const_cast<char *>(context->address.c_str()), const_cast<char *>(context->peer.c_str()),
        const_cast<char *>(context->token.c_str()), buffer, sizeof(buffer));
    if (code != 0) {
        context->report = "{\"state\":\"error\",\"code\":" + std::to_string(code) +
            ",\"run\":" + std::to_string(context->sequence) + "}";
    } else {
        context->report = buffer;
    }
}

// 回到 ArkTS 线程完成 Promise，所有退出路径回收 async work。
void CompleteRuntimeProbe(napi_env env, napi_status status, void *data)
{
    auto *context = static_cast<RuntimeProbeContext *>(data);
    napi_value value = nullptr;
    const bool failed = status != napi_ok || !context->error.empty();
    const std::string text = failed ? "runtime-probe-worker-failed" : context->report;
    if (napi_create_string_utf8(env, text.c_str(), text.size(), &value) == napi_ok) {
        if (failed) {
            napi_reject_deferred(env, context->deferred, value);
        } else {
            napi_resolve_deferred(env, context->deferred, value);
        }
    }
    napi_delete_async_work(env, context->work);
    delete context;
}

// 限定唯一序列为正 int32，拒绝截断、小数和无界输入。
napi_value CoreRuntimeProbe(napi_env env, napi_callback_info info)
{
    napi_value argument = nullptr;
    size_t count = 1;
    double sequence = 0;
    if (napi_get_cb_info(env, info, &count, &argument, nullptr, nullptr) != napi_ok || count != 1 ||
        napi_get_value_double(env, argument, &sequence) != napi_ok || !std::isfinite(sequence) ||
        sequence < 1 || sequence > 2147483647 || std::floor(sequence) != sequence) {
        napi_throw_type_error(env, nullptr, "coreRuntimeProbe expects a positive int32 sequence");
        return nullptr;
    }
    auto *context = new (std::nothrow) RuntimeProbeContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "runtime probe allocation failed");
        return nullptr;
    }
    context->sequence = static_cast<uint64_t>(sequence);
    napi_value promise = nullptr;
    napi_value name = nullptr;
    if (napi_create_promise(env, &context->deferred, &promise) != napi_ok ||
        napi_create_string_utf8(env, "coreRuntimeProbe", NAPI_AUTO_LENGTH, &name) != napi_ok) {
        delete context;
        napi_throw_error(env, nullptr, "runtime probe promise creation failed");
        return nullptr;
    }
    if (napi_create_async_work(env, nullptr, name, ExecuteRuntimeProbe, CompleteRuntimeProbe, context,
        &context->work) != napi_ok || napi_queue_async_work(env, context->work) != napi_ok) {
        napi_value error = nullptr;
        napi_create_string_utf8(env, "runtime probe queue failed", NAPI_AUTO_LENGTH, &error);
        napi_reject_deferred(env, context->deferred, error);
        if (context->work != nullptr) { napi_delete_async_work(env, context->work); }
        delete context;
    }
    return promise;
}

// 所有文本先限制长度，防止跨 C ABI 形成无界字符串或网络目标。
bool ReadProbeString(napi_env env, napi_value value, std::string &output)
{
    size_t length = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok || length > 128) {
        return false;
    }
    output.resize(length + 1);
    size_t copied = 0;
    if (napi_get_value_string_utf8(env, value, &output[0], output.size(), &copied) != napi_ok ||
        copied != length) { return false; }
    output.resize(length);
    return output.find('\0') == std::string::npos;
}

// 一次性 run 只创建或回收自己的服务，网络白名单在 Go 层再次校验。
napi_value CoreEchoControl(napi_env env, napi_callback_info info)
{
    napi_value arguments[5] = {};
    size_t count = 5;
    double sequence = 0;
    std::string action, address, peer, token;
    if (napi_get_cb_info(env, info, &count, arguments, nullptr, nullptr) != napi_ok || count != 5 ||
        !ReadProbeString(env, arguments[0], action) ||
        napi_get_value_double(env, arguments[1], &sequence) != napi_ok || !std::isfinite(sequence) ||
        sequence < 1 || sequence > 2147483647 || std::floor(sequence) != sequence ||
        !ReadProbeString(env, arguments[2], address) || !ReadProbeString(env, arguments[3], peer) ||
        !ReadProbeString(env, arguments[4], token) || (action != "start" && action != "stop")) {
        napi_throw_type_error(env, nullptr, "invalid core echo control arguments");
        return nullptr;
    }
    auto *context = new (std::nothrow) RuntimeProbeContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "echo probe allocation failed");
        return nullptr;
    }
    context->sequence = static_cast<uint64_t>(sequence);
    context->echoAction = action == "start" ? 1 : 2;
    context->address = address;
    context->peer = peer;
    context->token = token;
    napi_value promise = nullptr;
    napi_value name = nullptr;
    if (napi_create_promise(env, &context->deferred, &promise) != napi_ok ||
        napi_create_string_utf8(env, "coreEchoControl", NAPI_AUTO_LENGTH, &name) != napi_ok) {
        delete context;
        napi_throw_error(env, nullptr, "echo probe promise creation failed");
        return nullptr;
    }
    if (napi_create_async_work(env, nullptr, name, ExecuteEchoProbe, CompleteRuntimeProbe, context,
        &context->work) != napi_ok || napi_queue_async_work(env, context->work) != napi_ok) {
        napi_value error = nullptr;
        napi_create_string_utf8(env, "echo probe queue failed", NAPI_AUTO_LENGTH, &error);
        napi_reject_deferred(env, context->deferred, error);
        if (context->work != nullptr) { napi_delete_async_work(env, context->work); }
        delete context;
    }
    return promise;
}
} // namespace

void RegisterRuntimeProbe(napi_env env, napi_value exports)
{
    napi_property_descriptor method = {"coreRuntimeProbe", nullptr, CoreRuntimeProbe, nullptr, nullptr,
        nullptr, napi_default, nullptr};
    napi_define_properties(env, exports, 1, &method);
    napi_property_descriptor echo = {"coreEchoControl", nullptr, CoreEchoControl, nullptr, nullptr,
        nullptr, napi_default, nullptr};
    napi_define_properties(env, exports, 1, &echo);
}
