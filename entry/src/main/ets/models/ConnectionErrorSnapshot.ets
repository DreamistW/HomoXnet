// 两种协议共用错误展示快照，状态模型不依赖 UI 或平台服务。
export interface ConnectionErrorSnapshot {
  connectionError: string;
  connectionErrorDetail: string;
  connectionErrorTitle: string;
  // 预期业务提示重开时继续隐藏诊断信息。
  connectionErrorShowStack?: boolean;
}
