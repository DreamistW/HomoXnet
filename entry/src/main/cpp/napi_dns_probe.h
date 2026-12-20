#ifndef HOMOXNET_NAPI_DNS_PROBE_H
#define HOMOXNET_NAPI_DNS_PROBE_H

#include "napi/native_api.h"

// 注册系统级 DNS/套接字诊断探针：UDP/TCP DNS 查询、出口解析、
// TCP 交换、HTTP 套接字快照与 fd 状态。阻塞工作均在 async worker 执行。
void RegisterDnsProbeExports(napi_env env, napi_value exports);

#endif // HOMOXNET_NAPI_DNS_PROBE_H
