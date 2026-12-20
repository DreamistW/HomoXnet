#pragma once

#include "napi/native_api.h"

// 注册无账户数据的工具链探针；阻塞工作始终在 Native worker 中执行。
void RegisterRuntimeProbe(napi_env env, napi_value exports);
