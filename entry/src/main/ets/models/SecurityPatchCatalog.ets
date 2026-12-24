// 对应 vpn-cores.lock.json 中的 security-patch-catalog.json，升级核心时同步。
// CVE 对应已采用的上游修复版本，TS 编号保留上游公告类型。
export interface SecurityPatchGroup {
  id: string;
  name: string;
  version: string;
  cves: string[];
  advisories: string[];
}

export const SECURITY_PATCH_GROUPS: SecurityPatchGroup[] = [
  {
    id: "tailscale",
    name: "Tailscale",
    version: "v1.106.8",
    cves: ["CVE-2026-111943"],
    advisories: ["TS-2026-011", "TS-2026-013"]
  },
  {
    id: "libtailscale",
    name: "libtailscale",
    version: "ac7ed43",
    cves: [],
    advisories: ["TS-2026-012"]
  },
  {
    id: "go-standard",
    name: "Go \u6807\u51c6\u5e93",
    version: "go1.27.5",
    cves: ["CVE-2026-39821", "CVE-2026-46600", "CVE-2026-33818", "CVE-2026-56859", "CVE-2026-56853", "CVE-2026-56862", "CVE-2026-56858", "CVE-2026-56860", "CVE-2026-94448", "CVE-2026-97030", "CVE-2026-78659", "CVE-2026-56866", "CVE-2026-97031", "CVE-2026-94440", "CVE-2026-78667", "CVE-2026-78660", "CVE-2026-78669", "CVE-2026-78663", "CVE-2026-94439", "CVE-2026-97032", "CVE-2026-111943", "CVE-2026-97054", "CVE-2026-97048", "CVE-2026-97050", "CVE-2026-97049", "CVE-2026-97053", "CVE-2026-97044", "CVE-2026-97047"],
    advisories: []
  },
  {
    id: "go-toolchain",
    name: "Go \u6784\u5efa\u5de5\u5177",
    version: "go1.27.5",
    cves: ["CVE-2026-56864", "CVE-2026-56865", "CVE-2026-94444", "CVE-2026-94447", "CVE-2026-97033", "CVE-2026-97034", "CVE-2026-97035", "CVE-2026-97037", "CVE-2026-97038", "CVE-2026-97039", "CVE-2026-97040", "CVE-2026-97041", "CVE-2026-97042", "CVE-2026-97043"],
    advisories: []
  },
  {
    id: "x-net",
    name: "golang.org/x/net",
    version: "v0.62.0",
    cves: ["CVE-2026-78659", "CVE-2026-78660", "CVE-2026-78669", "CVE-2026-78663", "CVE-2026-97032"],
    advisories: []
  },
  {
    id: "x-crypto",
    name: "golang.org/x/crypto",
    version: "v0.59.0",
    cves: ["CVE-2026-56854", "CVE-2026-78662", "CVE-2026-56855"],
    advisories: []
  },
  {
    id: "x-text",
    name: "golang.org/x/text",
    version: "v0.44.0",
    cves: ["CVE-2026-56851"],
    advisories: []
  },
  {
    id: "x-mod",
    name: "golang.org/x/mod",
    version: "v0.43.0",
    cves: ["CVE-2026-56864", "CVE-2026-56865"],
    advisories: []
  }
];
