import { deviceInfo } from '@kit.BasicServicesKit';

// 应用范围选择器显示名称，VPN 配置使用鸿蒙包名。
export interface ScopeApp {
  name: string;
  bundle: string;
}

// 静态候选目录，不表示已安装；预置项均为公开应用包名。
export function scopeApps(): ScopeApp[] {
  const pc: boolean = deviceInfo.deviceType === '2in1';
  const apps: ScopeApp[] = [
    { name: '华为浏览器', bundle: 'com.huawei.hmos.browser' },
    { name: '海泰浏览器', bundle: 'com.haitai.htbrowser' },
    { name: '夸克', bundle: 'com.quark.ohosbrowser' },
    { name: 'QQ浏览器', bundle: 'com.tencent.mtthm' },
    { name: '微信', bundle: pc ? 'com.tencent.wechat.pc' : 'com.tencent.wechat' },
    { name: 'QQ', bundle: pc ? 'com.tencent.harmonyqq' : 'com.tencent.mqq' },
    { name: '小红书', bundle: 'com.xingin.xhs_hos' },
    { name: '知乎', bundle: 'com.zhihu.hmos' },
    { name: '微博', bundle: 'com.sina.weibo.stage' },
    { name: '百度贴吧', bundle: 'com.baidu.tiebaapp' },
    { name: 'IT之家', bundle: 'com.ruanmei.ithome.hosnext' },
    { name: '哔哩哔哩', bundle: 'yylx.danmaku.bili' },
    { name: '抖音', bundle: 'com.ss.hm.ugc.aweme' },
    { name: '快手', bundle: 'com.kuaishou.hmapp' },
    { name: '腾讯视频', bundle: 'com.tencent.videohm' },
    { name: '爱奇艺', bundle: 'com.qiyi.video.hmy' },
    { name: '优酷', bundle: 'com.youku.next' },
    { name: '央视频', bundle: 'com.cctv.yangshipin.app.harmonyp' },
    { name: 'QQ音乐', bundle: 'com.tencent.hm.qqmusic' },
    { name: '喜马拉雅', bundle: 'com.ximalaya.ting.xmharmony' },
    { name: '企业微信', bundle: 'com.tencent.wework.hmos' },
    { name: '钉钉', bundle: pc ? 'com.dingtalk.hmos.pc' : 'com.dingtalk.hmos' },
    { name: '飞书', bundle: pc ? 'com.ss.feishu_pc' : 'com.ss.feishu' },
    { name: 'WPS Office', bundle: pc ? 'cn.wps.office.hap' : 'cn.wps.mobileoffice.hap' },
    { name: '华为邮件', bundle: 'com.huawei.hmos.email' },
    { name: 'Homowarden', bundle: 'com.dreamist.homowarden' },
    { name: 'HomoXterm', bundle: 'com.dreamist.homoxterm' },
    { name: '百度网盘', bundle: 'com.baidu.netdisk.hmos' },
    { name: '豆包', bundle: 'com.larus.nova.hm' },
    { name: '向日葵远程控制', bundle: 'com.oray.sunloginclient' },
    { name: '月光盒子', bundle: 'com.xiaobai.moonlight' },
    { name: 'Moonlight V+', bundle: 'com.alkaidlab.sdream' },
    { name: 'FancyDesk', bundle: 'top.frankhan.resk' },
    { name: 'FinPlayer', bundle: 'org.ohpg.fin.player' },
    { name: '流舟文件', bundle: 'com.liuzho.file.explorer.hmos' }
  ];
  const platformApps: ScopeApp[] = pc ? [
    { name: '迅雷', bundle: 'com.xunlei.thunder' },
    { name: '迅雷影音', bundle: 'com.xunlei.xmp' },
    { name: 'Xshell', bundle: 'com.netsarang.xshell' },
    { name: 'Oseasy 虚拟机', bundle: 'com.oseasy1.ohvm' },
    { name: 'WorkBuddy', bundle: 'com.tencent.workbuddy' }
  ] : [
    { name: '酷安', bundle: 'com.coolapk.hmclient' },
    { name: '小黑盒', bundle: 'com.max.hos.xiaoheihe' },
    { name: '华为音乐', bundle: 'com.huawei.hmsapp.music' },
    { name: 'QQ邮箱', bundle: 'com.tencent.qqmail.hmos' },
    { name: '网易邮箱', bundle: 'com.netease.ohmail' },
    { name: '高德地图', bundle: 'com.amap.hmapp' },
    { name: '百度地图', bundle: 'com.baidu.hmmap' },
    { name: '携程旅行', bundle: 'com.ctrip.harmonynext' },
    { name: '阿里云', bundle: 'com.alibaba.aliyunhmos' }
  ];
  return apps.concat(platformApps);
}
