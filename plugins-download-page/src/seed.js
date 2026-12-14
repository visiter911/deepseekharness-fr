/**
 * dsh-download-page / src/seed.js —— 旧 CLI 的硬编码文案（只用于首次播种）
 *
 * tools/share_server.js 里的 NOTES 表只在这一处保留：登记表不存在时按这些文案
 * 注册 _share/*.apk，之后所有文案都住在 downloads.json 里，改文案不必改代码。
 * 保留 GSplat 那一项是因为它就在 _share 里、且旧页面本来就会显示它。
 */

export const SEED_NOTES = {
  'DSH-1.9.2-arm64-v8a.apk': {
    title: 'DSH 1.9.2 · arm64-v8a',
    tag: '推荐',
    notes: ['真机（绝大多数安卓手机/平板）用这个', '内置 PowerShell 7 运行时，首次启动自动解压到应用私有目录'],
  },
  'DSH-1.9.2-x86_64.apk': {
    title: 'DSH 1.9.2 · x86_64',
    tag: '模拟器',
    notes: ['安卓模拟器 / x86 设备用这个', '与 arm64 版功能完全相同，只是 ABI 不同'],
  },
  'DSH-1.9.2.apk': {
    title: 'DSH 1.9.2（旧）',
    tag: '历史',
    notes: ['上一轮构建，保留作回退'],
  },
  'GSplat-Camera-1.5-udp-discovery.apk': {
    title: 'GSplat Camera 1.5',
    tag: '高斯泼溅',
    notes: [
      '手机当相机，把画面实时推到电脑上的 3DGS 管线',
      '不用填电脑 IP：启动后在局域网广播自动找后端（电脑上的后端会应答）',
      '首次启动需授予相机权限',
    ],
  },
}
