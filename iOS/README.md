# iOS 编译、打包与使用

## 环境要求

- iOS 17 或更高版本
- Xcode 26 或兼容版本
- 模拟器运行需要安装对应的 iOS runtime
- XcodeGen（`brew install xcodegen`）
- 真机安装和分发需要有效的 Apple 开发签名

以下命令均从仓库根目录执行。

## 准备工程

可直接打开 `iOS/WindWhisperiOS.xcodeproj`。修改工程配置时，编辑 `iOS/project.yml` 后重新生成：

```bash
xcodegen generate --spec iOS/project.yml
```

更新共享词库后，重新生成 iOS 词库：

```bash
./Scripts/generate-ios-dictionary.sh
```

生成时先将词条繁转简，再按 8,105 字白名单过滤；按“词条、编码、来源”去重，
保留最高权重，同权重保留最早原始顺序。不同读音、编码和来源分别保留。
最后保留四键以内的音形编码、全部拼音单字及权重至少 1,000 的词语。
生成器会校验转换和去重用例、各来源词条数及 3.5 MB 体积上限。
当前生成词库包含 74,018 条音形、10,384 条拼音和 20,823 条词语记录。

## 编译与模拟器安装

```bash
xcodebuild \
  -project iOS/WindWhisperiOS.xcodeproj \
  -scheme WindWhisper \
  -configuration Debug \
  -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build/iOSDerivedData \
  build CODE_SIGNING_ALLOWED=NO
```

产物：`build/iOSDerivedData/Build/Products/Debug-iphonesimulator/WindWhisper.app`。

在 Xcode 中选择 `WindWhisper` scheme 和一个 iPhone 模拟器，按 `Command-R` 安装并运行。
不要选择无法单独安装的 `WindWhisperKeyboard` 扩展。没有可用模拟器时，
在 Xcode 的 Settings → Components 中安装 iOS runtime。

## 真机安装

1. 在 Xcode 的 Signing & Capabilities 中，为 `WindWhisper` 和 `WindWhisperKeyboard`
   选择同一个 Development Team。
2. 为两个目标配置可用的 Bundle ID 和 `group.com.shendongchun.windwhisper` App Group。
   如需替换标识，同步修改 `iOS/project.yml`、两个 entitlements 文件及源码中的对应标识，再生成工程。
3. 连接已开启开发者模式的 iPhone，选择该设备并运行 `WindWhisper` scheme。
4. 首次运行时按系统提示信任开发者证书。

## 打包与分发

完成签名配置后，在 Xcode 中选择 `WindWhisper` scheme 和通用 iOS 设备目标，
执行 Product → Archive。也可在命令行归档：

```bash
xcodebuild \
  -project iOS/WindWhisperiOS.xcodeproj \
  -scheme WindWhisper \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath build/WindWhisperiOS.xcarchive \
  archive
```

在 Xcode Organizer 中打开归档，选择 Distribute App，根据账号权限上传至
App Store Connect / TestFlight，或导出用于已注册设备的安装包。
模拟器构建产物不能直接安装到 iPhone。

## 启用与使用

1. 打开宿主 App，选择“小鹤音形”“小鹤双拼”或“风语全拼”。
2. 在“设置 → 通用 → 键盘 → 键盘 → 添加新键盘”中添加“风语”。
3. 建议进入风语的键盘设置并开启“允许完全访问”，以获得完整的第三方键盘系统能力。
4. 在备忘录等普通文本框中，长按系统键盘的地球图标并选择风语。

- 编码像系统键盘一样以标记文本显示在输入框中，选词后被替换为中文。若个别 App 中显示异常，
  可在宿主 App 中关闭“在输入框中显示编码”，改为显示在候选栏左侧。
- 点击候选或按空格提交中文；横向滚动候选栏查看更多候选。
- 按回车直接提交当前英文编码并清空候选，不额外换行；无编码时正常换行。
- 按退格删除一个未提交编码；没有编码时删除正文文字。
- 点击“中英”切换输入模式；有未提交编码时先按原样提交编码。
- 切换输入框或收起键盘时，取消尚未提交的编码。
- 修改输入方案后若未生效，切换键盘或重新打开输入 App。

未开启“允许完全访问”时，风语仍可只读访问 App Group 中的宿主配置、输入方案和自定义词组，
并使用内置词库进行中文输入和候选选择。键盘私有目录中的词频学习和联想学习不依赖“允许完全访问”。
当前已观察到关闭完全访问后按键声音与震动反馈会消失；输入、候选和词库查询不受影响。
当前版本不使用网络，也不会向 App Group 写入数据。

### 自定义词组

仅小鹤音形使用自定义词组。在宿主 App 打开“自定义词组”，点击加号，填写词组和
1～4 个英文字母的快捷编码。点击已有词组可编辑，向左滑动可删除。
编码自动保存为小写，同词组和编码不能重复添加。

保存后键盘会在下次激活或轮询检查时加载更新，无需重装。自定义词组保存在 App Group 共享目录，
键盘只读使用；修改词组仍由宿主 App 完成。

右上角菜单可导入或导出词组文件（`custom_words.tsv`，UTF-8，每行“词组<Tab>编码<Tab>可选权重”），
与 macOS、Windows 版导出的文件通用。导入会在确认后用文件中的词组替换当前全部词组。

### 完全访问说明

“允许完全访问”是 iOS 对第三方键盘的系统开关。风语开启它不是为了上传输入内容，
而是为了获得完整的键盘系统能力。根据当前设备上的实际表现，关闭该开关后按键声音与震动反馈不可用；
中文输入、候选、输入方案读取、自定义词组读取以及键盘私有目录中的词频学习仍可工作。

宿主 App 的“按键反馈”中可以开关“按键声音”（默认开启）并调整“震动强度”（0%～100%，设为 0% 可关闭震动）。
按键声音使用 iOS 原生键盘音效区分普通按键、删除键和功能修饰键，并遵循系统音量与静音开关，方便 iPad 等无震动马达的机型使用。
该设置保存到 App Group，由键盘只读加载。开启完全访问后，系统才会提供完整的第三方键盘声音与震动能力；
关闭完全访问时，即使已开启声音或震动强度大于 0%，系统也可能不产生反馈。

## 常见问题

- **找不到风语键盘**：确认已安装宿主 App；必要时删除 App 后重新安装，再添加键盘。
- **键盘显示“引擎不可用”**：检查扩展是否包含 `fy.dict.yaml`，并确认两个目标的 App Group
  配置一致。修改权限配置后需重新签名安装。
- **升级后仍显示旧版本**：在系统键盘设置中移除风语并重新添加，必要时重装宿主 App。
- **密码框或部分 App 无法使用**：iOS 会在安全文本框等场景切换到系统键盘，App 也可禁止第三方键盘。
