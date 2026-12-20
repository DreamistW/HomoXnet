import { fileIo } from '@kit.CoreFileKit';
import { vpnExtension } from '@kit.NetworkKit';
import { scopeApps } from './VpnAppCatalog';

// API 23 支持每种应用名单最多 256 个包名。
export const SCOPE_LIMIT = 256;
const SCOPE_FILE = 'vpn-app-scope-v1.json';

// 0 全局、1 仅选定、2 排除；切换模式不改变开关或自定义目录。
export interface AppScopeState {
  mode: number;
  selected: string[];
  custom: string[];
}

// 保留大小写，不接受通配符、空段及包名以外的输入。
export function validBundle(bundle: string): boolean {
  return typeof bundle === 'string' && bundle.length >= 7 && bundle.length <= 128 &&
    /^[a-zA-Z](?:[a-zA-Z0-9_]*[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9_]*[a-zA-Z0-9])?){2,}$/.test(bundle);
}

// 排序只作用于副本；未启用条目和展示顺序不影响正在运行的隧道。
export function scopeKey(state: AppScopeState): string {
  return state.mode === 0 ? '0' : `${state.mode}:${state.selected.slice().sort().join(',')}`;
}

// 目录升级时将已转为预置的自定义项合并，保留原开关。
function checkedScope(state: AppScopeState): AppScopeState {
  if (![0, 1, 2].includes(state.mode) || !Array.isArray(state.custom) || !Array.isArray(state.selected) ||
    state.custom.length > SCOPE_LIMIT || state.selected.length > SCOPE_LIMIT) {
    throw new Error('Invalid VPN application scope');
  }
  const known = new Set<string>();
  for (const app of scopeApps()) { known.add(app.bundle); }
  const custom: string[] = [];
  for (const bundle of state.custom) {
    if (!validBundle(bundle) || custom.includes(bundle)) { throw new Error('Invalid custom application'); }
    if (!known.has(bundle)) { custom.push(bundle); known.add(bundle); }
  }
  const selected = new Set<string>();
  for (const bundle of state.selected) {
    // 仅忽略已移除的旧预置项；用户自定义的同名包仍按原样交给系统。
    if (!known.has(bundle) && (bundle === 'com.easy.hmos.abroad' || bundle === 'com.droi.tong')) { continue; }
    if (!known.has(bundle) || selected.has(bundle)) { throw new Error('Invalid application selection'); }
    selected.add(bundle);
  }
  return { mode: state.mode, custom: custom, selected: Array.from(selected) };
}

// 仅首次使用默认全局，读取损坏时不能静默扩大生效范围。
export function loadScope(filesDir: string): AppScopeState {
  const path = `${filesDir}/${SCOPE_FILE}`;
  if (!fileIo.accessSync(path)) { return { mode: 0, custom: [], selected: [] }; }
  return checkedScope(JSON.parse(fileIo.readTextSync(path)) as AppScopeState);
}

// UI 单写，原子替换后 Extension 才能读取新的完整选择。
export function saveScope(filesDir: string, state: AppScopeState): void {
  const next = checkedScope(state);
  if (next.custom.length + scopeApps().length > SCOPE_LIMIT) {
    const previous = loadScope(filesDir);
    if (next.custom.some((bundle: string): boolean => !previous.custom.includes(bundle))) {
      throw new Error('VPN application limit exceeded');
    }
  }
  const data = JSON.stringify(next);
  const path = `${filesDir}/${SCOPE_FILE}`;
  const temporary = `${path}.tmp`;
  const file = fileIo.openSync(temporary, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
  try {
    if (fileIo.writeSync(file.fd, data) !== data.length) { throw new Error('Incomplete application scope'); }
    fileIo.fsyncSync(file.fd);
  } finally { fileIo.closeSync(file); }
  fileIo.renameSync(temporary, path);
}

// 两个字段互斥；空数组原样交给系统，路由仍由协议引擎决定。
export function applyScope(config: vpnExtension.VpnConfig, state: AppScopeState): void {
  if (state.mode === 1) { config.trustedApplications = state.selected.slice(); }
  if (state.mode === 2) { config.blockedApplications = state.selected.slice(); }
}
