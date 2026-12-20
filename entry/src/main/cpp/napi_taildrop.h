#ifndef HOMOXNET_NAPI_TAILDROP_H
#define HOMOXNET_NAPI_TAILDROP_H

#include "napi/native_api.h"

#include <string>

// 产品级 Taildrop 桥：显式 profileId 的列表、发送、取消与收件导出/确认。
// 旧 tailnetTaildrop（全局默认会话）保留为诊断兼容入口，二者不共享会话状态。
void RegisterTaildropExports(napi_env env, napi_value exports);

// 生命周期路径（detach/stop）在持有 gTailnetMutex 时调用：取消该档案
// 全部进行中的传输，并做有界等待，避免关闭 server 时仍有 TLS 写入。
void CancelTaildropTransfersForProfile(const std::string &profileId);

#endif // HOMOXNET_NAPI_TAILDROP_H
