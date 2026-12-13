<div align="center">
    <img width="200" height="200" src="assets/images/logo/logo.png">
</div>



<div align="center">
    <h1>PiliPlus</h1>
<div align="center">

中文 | [English](README.en.md)

![GitHub repo size](https://img.shields.io/github/repo-size/kkren/PiliPlus)
![GitHub Repo stars](https://img.shields.io/github/stars/kkren/PiliPlus)
![GitHub all releases](https://img.shields.io/github/downloads/kkren/PiliPlus/total)
</div>
    <p>使用Flutter开发的BiliBili第三方客户端</p>
    
<img src="assets/screenshots/510shots_so.png" width="32%" alt="home" />
<img src="assets/screenshots/174shots_so.png" width="32%" alt="home" />
<img src="assets/screenshots/850shots_so.png" width="32%" alt="home" />
<br/>
<img src="assets/screenshots/main_screen.png" width="96%" alt="home" />
<br/>
</div>


<br/>

## 项目说明

本项目基于 [PiliPlus](https://github.com/bggRGjQaUbCoE/PiliPlus)，主要面向 Android 平台做针对性的适配、构建和自用发布。

本仓库的新增改动如下：

- [x] 新增 Android 实验性 Media3 播放后端，可在设置中切换 MediaKit / Media3。
- [x] Media3 后端加载时显示网络速度。
- [x] 集成[线程撕裂者下载加速](docs/thread-ripper.md)，支持 MediaKit / Media3 和自动画质，根据当前视频的节点表现自动调度，默认开启。
- [x] 启用预测性返回手势。
- [ ] 哔哩必连投屏

## 本仓库维护平台

- [x] Android
- [ ] iOS / Windows / Linux 等其他平台沿用上游代码，本仓库不做发布构建

[![Packaging status](https://repology.org/badge/vertical-allrepos/piliplus.svg)](https://repology.org/project/piliplus/versions)


## 下载

可以通过本仓库右侧 Releases 下载 Android APK，也可以拉取代码到本地编译。

<br/>

## 声明

此项目（PiliPlus）是个人为了兴趣而开发，仅用于学习和测试，请于下载后24小时内删除。
所用API皆从官方网站收集，不提供任何破解内容。
在此致敬原作者：[guozhigq/pilipala](https://github.com/guozhigq/pilipala)
在此致敬上游作者：[orz12/PiliPalaX](https://github.com/orz12/PiliPalaX)
本仓库做了更激进的修改，感谢原作者的开源精神。

感谢使用


<br/>

## 致谢

- [bilibili-API-collect](https://github.com/SocialSisterYi/bilibili-API-collect)
- [flutter_meedu_videoplayer](https://github.com/zezo357/flutter_meedu_videoplayer)
- [media-kit](https://github.com/media-kit/media-kit)
- [Make Bilibili Great Than Ever Before — Thread Ripper](https://github.com/SukkaW/Make-Bilibili-Great-Than-Ever-Before/pull/31)
- [lemonteaau/PiliPlus](https://github.com/lemonteaau/PiliPlus)（原生下载层移植参考）
- [nishuodedui1145-del/PiliPlus](https://github.com/nishuodedui1145-del/PiliPlus)（集成参考）
- [dio](https://pub.dev/packages/dio)
- [预测性返回手势](https://github.com/Starfallan/PiliNara)
- 等等

<br/>
<br/>
<br/>

## Star History

<a href="https://www.star-history.com/#kkren/PiliPlus&Date">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=kkren/PiliPlus&type=Date&theme=dark" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=kkren/PiliPlus&type=Date" />
   <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=kkren/PiliPlus&type=Date" />
 </picture>
</a>
