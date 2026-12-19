# CatPaw 壳（iOS 验证包）

Flutter UI + 内嵌 NodeMobile（Node 18.20.4）运行 CatPaw 源包的最小 iOS 壳。
验证目标：自签安装后能拉出站源列表、进站分类、看详情选集、播一集。

## 工作方式

1. App 启动后按源地址（默认预填，可改）下载 `index.js.md5`，MD5 校验后
   下载 `index.js` + `index.config.js` 到 Documents/catpaw/bundle/。
2. iOS 原生层在后台线程启动 NodeMobile，运行包内 `bootstrap.js`：
   设置 `catServerFactory` / `catDartServerPort` 宿主契约，固定端口 9978，
   `NODE_PATH` 指向 Documents/catpaw/data/，然后 `bundle.start(config)`。
3. Flutter UI 调本地服务：`GET /config` 站源列表，
   `POST /spider/<key>/<type>/{init,home,category,detail,play,search}`，
   首页/通用配置/AI助手/Cookie备份用 WebView 打开包内网页。

## 构建

GitHub Actions（macos-26，Xcode 26）自动构建未签名 IPA：
下载 NodeMobile.xcframework → flutter pub get → tool/patch_ios.py 补丁
Xcode 工程（嵌入 framework、NodeRunner、bootstrap.js）→
`flutter build ios --release --no-codesign` → 打包 IPA 上传 artifact 并发 Release。

## 安装

下载 Release 里的 `catpaw-shell-unsigned.ipa`，用 LCSign 或巨魔自签安装。

## 真机验证清单

- [ ] 打开 App，状态显示「就绪：81 个站源」
- [ ] 点一个站，分类和列表能加载
- [ ] 点一部片，详情选集出现，点一集能播放
- [ ] 右上角首页/通用配置/AI助手/Cookie备份 WebView 能打开
