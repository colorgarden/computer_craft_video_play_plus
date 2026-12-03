# legacy/

这些是仓库里**旧版**的文件，已被 src/ 下的新实现取代，仅作存档保留。

| 文件 | 说明 |
| --- | --- |
| play.lua | 旧版播放器：硬编码 
ewgmapi.liulikeji.cn 后端，走 POST /api/video_frame/async |
| speakerlib.lua | 旧版音频库副本（现在由 installer 自动从花璃科技代码站拉取） |

新版入口是 [\src/play.lua\](../src/play.lua)，安装用 [\src/installer.lua\](../src/installer.lua)。

新实现不再依赖任何后端 API，改用 HTTP Range 从静态资源取帧，
并支持 DirectGPU / tm_gpu 两种图形后端。
