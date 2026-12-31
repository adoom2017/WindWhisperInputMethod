# 第三方组件清单

## 风语词库

`Resources/fy.dict.yaml` 是项目内置的合并词库，包含全拼、双拼、音形和辅助候选数据。文件中的 `weight` 与 `original-order` 列保留合并前的候选优先级。

其中全拼与小鹤双拼使用的 `pinyin` 单字表与 `essay` 词组表由 `Scripts/update-pinyin-dictionary.py` 生成，数据源自 [万象词库（amzxyz/rime-wanxiang-data）](https://github.com/amzxyz/rime-wanxiang-data) `wanxiang` 分支的 `zi.dict.yaml`、`jichu.dict.yaml` 与 `duoyin.dict.yaml`（经 [metasequoiaime/msime-dictionary](https://github.com/metasequoiaime/msime-dictionary) 锁定与整理），作者 amzxyz，按 [CC BY 4.0（署名 4.0 国际）](https://creativecommons.org/licenses/by/4.0/) 许可使用。

词库来源、许可和生成规则以项目提交记录及 `docs/DICTIONARY_AUDIT.md` 为准。小鹤音形部分为用户自行提供的本地词库。

## iOS 小字集

`iOS/Resources/allowed_characters.txt` 派生自
[mozillazg/pinyin-data](https://github.com/mozillazg/pinyin-data) 的
[`tools/china-8105-06062014.txt`](https://github.com/mozillazg/pinyin-data/blob/923b108dc5d45dee061324c011b478fb649f8b73/tools/china-8105-06062014.txt)，
固定提交为 `923b108dc5d45dee061324c011b478fb649f8b73`。该字表包含完整的 8,105 个唯一字符，
用作 iOS 内置词库的字符边界，不包含之前 GPL 来源版本额外收录的字符。

上游许可证为 MIT，Copyright (c) 2016 mozillazg；完整原文保存在
[`pinyin-data-MIT.txt`](pinyin-data-MIT.txt)，并随 iOS 键盘扩展打包。
`Scripts/import-ios-characters.rb` 校验上游文件 SHA256 后提取 Unicode 码点，保留源文件顺序。
此 MIT 许可仅适用于字表来源，不改变合并词库中其他数据的来源及适用许可。

## iOS 输入联想

`iOS/Resources/predict.txt` 派生自 [rime/librime-predict](https://github.com/rime/librime-predict)
发布的 [`data-1.0/predict.txt`](https://github.com/rime/librime-predict/releases/tag/data-1.0)
（SHA256 `df0f7a9ef96569da402d9ea2376aefad4d15382ebcccb05ec84a0acbc00c7f83`），
该数据由 [rime-essay](https://github.com/rime/rime-essay) 与
[rime-octagram-data](https://github.com/lotem/rime-octagram-data) 生成，上游许可为 LGPL-3.0。
`Scripts/generate-ios-predictions.sh` 校验上游文件后转换为简体，只保留 iOS 词库中的词，
每个词最多保留 10 个联想词。键盘从用户输入中学到的联想只保存在本机，不含第三方数据。

## 风语代码

应用代码由项目维护者编写，使用 Apple InputMethodKit、AppKit 和 Swift 系统框架。

## 离线中英翻译词表

`Resources/zh-en.tsv` 由 `Scripts/build-translation-glossary.py` 生成，英文释义与音标数据源自 [skywind3000/ECDICT](https://github.com/skywind3000/ECDICT) 提交 `bc015ed2e24a7abef49fc6dbbb7fe32c1dadaf8b`，Copyright (c) 2025 Linwei，按 **MIT** 许可证使用（完整原文见 [`ECDICT-MIT.txt`](ECDICT-MIT.txt)）。

## 本机上文推理模型与运行时

- **Zhiyi zhen-mini-E15M (`laya.mini.w4.onnx`)**：位于 `Resources/ContextModel/`，源自 [zhiyi-ime/zhiyi-zhen-mini-E15M](https://huggingface.co/zhiyi-ime/zhiyi-zhen-mini-E15M)（基于 `jhu-clsp/mmBERT-small`），遵循 **Apache-2.0** 许可证（原文见 `Resources/ContextModel/LICENSE`）。
- **Microsoft ONNX Runtime (`libonnxruntime.dylib`)**：位于 `Vendor/onnxruntime/`，按 **MIT** 许可证使用（原文见 `Vendor/onnxruntime/LICENSE`）。

## 风语图标

应用图标、输入法菜单图标和切换器图标均为风语原创资源。
