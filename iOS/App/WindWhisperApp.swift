import SwiftUI
import UniformTypeIdentifiers

@main
struct WindWhisperApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let sharedDefaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier)
            ?? .standard
        if sharedDefaults.object(forKey: KeyboardSharedPreferences.schemaKey) == nil,
           let legacySchema = UserDefaults.standard.string(forKey: KeyboardSharedPreferences.schemaKey) {
            sharedDefaults.set(legacySchema, forKey: KeyboardSharedPreferences.schemaKey)
        }
        _ = KeyboardSharedStorage.deviceId()
    }

    var body: some Scene {
        WindowGroup {
            SettingsView()
                .task {
                    Self.reconcileSyncedUserData()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Self.reconcileSyncedUserData()
                    }
                }
        }
    }

    private static func reconcileSyncedUserData() {
        if (try? KeyboardSharedStorage.synchronizeConfiguredFolder()) != nil {
            return
        }
        if let userData = try? KeyboardSharedStorage.userDataURL() {
            let store = CustomWordsStore(fileURL: userData.appendingPathComponent("custom_words.tsv"))
            _ = try? store.load()
        }
        KeyboardSharedStorage.postUserFrequencyDidSync()
    }
}

struct SettingsView: View {
    @AppStorage(
        KeyboardSharedPreferences.schemaKey,
        store: UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier)
    )
    private var schema = "flypyShape"

    @AppStorage(
        KeyboardSharedPreferences.hapticIntensityKey,
        store: UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier)
    )
    private var hapticIntensity = KeyboardSharedPreferences.defaultHapticIntensity

    @AppStorage(
        KeyboardSharedPreferences.keySoundEnabledKey,
        store: UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier)
    )
    private var keySoundEnabled = KeyboardSharedPreferences.defaultKeySoundEnabled

    @AppStorage(
        KeyboardSharedPreferences.inlineCompositionKey,
        store: UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier)
    )
    private var inlineComposition = KeyboardSharedPreferences.defaultInlineComposition

    @AppStorage(
        KeyboardSharedPreferences.inputPredictionKey,
        store: UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier)
    )
    private var inputPrediction = KeyboardSharedPreferences.defaultInputPrediction

    @AppStorage(
        KeyboardSharedPreferences.showDoublePinyinHintsKey,
        store: UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier)
    )
    private var showDoublePinyinHints = KeyboardSharedPreferences.defaultShowDoublePinyinHints

    @AppStorage(
        KeyboardSharedPreferences.clipboardCapsuleEnabledKey,
        store: UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier)
    )
    private var clipboardCapsuleEnabled = KeyboardSharedPreferences.defaultClipboardCapsuleEnabled

    @AppStorage(
        KeyboardSharedPreferences.autoPairPunctuationKey,
        store: UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier)
    )
    private var autoPairPunctuation = KeyboardSharedPreferences.defaultAutoPairPunctuation

    @Environment(\.openURL) private var openURL
    @State private var trialText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    BrandHeader()
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())

                Section {
                    SetupStep(number: 1, text: "打开“设置 → 通用 → 键盘 → 键盘”，点“添加新键盘”，选择“风语”。")
                    SetupStep(number: 2, text: "在键盘列表中点“风语”，开启“允许完全访问”，以获得按键声音与震动。")
                    SetupStep(number: 3, text: "输入时长按或轻点地球键，切换到风语。")
                    Button("打开设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    }
                } header: {
                    Text("开始使用")
                } footer: {
                    Text("不开启“允许完全访问”也能正常输入和选词，只是系统可能不提供按键声音与震动。")
                }

                Section("试一试") {
                    TextField("切换到风语后在这里输入", text: $trialText, axis: .vertical)
                        .lineLimit(1...4)
                }

                Section("输入方案") {
                    Picker("方案", selection: $schema) {
                        Text("小鹤音形").tag("flypyShape")
                        Text("小鹤双拼").tag("flypyPhonetic")
                        Text("风语全拼").tag("fullPinyin")
                    }
                }

                Section {
                    Toggle("双拼键位提示", isOn: $showDoublePinyinHints)
                } footer: {
                    Text("在使用小鹤音形或小鹤双拼时，在字母键右上角显示声母与韵母提示；切换到英文或风语全拼时自动隐藏。")
                }

                Section {
                    NavigationLink("自定义词组") {
                        CustomPhrasesView()
                    }
                    NavigationLink("多端数据同步") {
                        SyncSettingsView()
                    }
                } footer: {
                    Text("自定义词组仅在小鹤音形方案下生效；多端数据同步支持 iCloud Drive、OneDrive 等“文件”目录。")
                }

                Section {
                    Toggle("在输入框中显示编码", isOn: $inlineComposition)
                } header: {
                    Text("编码显示")
                } footer: {
                    Text("开启时，输入的编码像系统键盘一样显示在输入框里；关闭后显示在候选栏左侧。个别 App 中编码显示异常时，可以关闭此项。")
                }

                Section {
                    Toggle("输入联想", isOn: $inputPrediction)
                } footer: {
                    Text("上屏后在候选栏推荐接下来可能输入的词，例如输入“我们”后推荐“的”“都”“可以”。键盘会记住你常连着输入的词，把它们排到前面，记录只保存在本机；关闭后显示常用标点，也不再记录。")
                }

                Section {
                    Toggle("剪贴板快捷胶囊", isOn: $clipboardCapsuleEnabled)
                } footer: {
                    Text("检测到新复制的验证码、链接或文本时，在候选栏上方短暂显示快捷粘贴胶囊。点击粘贴、开始输入或片刻后自动清除，不保存任何历史记录。需开启“允许完全访问”。")
                }

                Section {
                    Toggle("成对符号自动补全", isOn: $autoPairPunctuation)
                } footer: {
                    Text("输入括号、书名号或引号（如 （、【、《、“”、（ 等）时自动补全右半边并将光标移到符号中间。中文模式下数字后的 。 和 ： 会自动转为半角 . 和 :。")
                }

                Section {
                    Toggle("按键声音", isOn: $keySoundEnabled)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("震动强度")
                            Spacer()
                            Text("\(Int(hapticIntensity * 100))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $hapticIntensity, in: 0...1, step: 0.05)
                            .accessibilityLabel("震动强度")
                            .accessibilityValue("\(Int(hapticIntensity * 100))%")
                    }
                } header: {
                    Text("按键反馈")
                } footer: {
                    Text("按键声音使用 iOS 原生键盘音效并遵循系统音量与静音开关，适用于 iPad 等无震动马达的机型。震动强度设为 0% 可关闭按键震动。关闭“允许完全访问”时，系统可能不提供第三方键盘的按键声音与震动反馈。")
                }

                Section("隐私") {
                    Label("所有输入和词库查询均在设备本地完成", systemImage: "lock.shield")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("风语输入法")
            .navigationBarTitleDisplayMode(.inline)
        }
        .tint(Brand.accent)
    }
}

/// Brand colors from docs/DESIGN_SYSTEM.md.
enum Brand {
    static let accent = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x86 / 255, green: 0xB6 / 255, blue: 0xCF / 255, alpha: 1)
            : UIColor(red: 0x2F / 255, green: 0x6B / 255, blue: 0x8A / 255, alpha: 1)
    })
    /// The icon tile stays the light-mode accent in both appearances, like the app icon.
    static let tile = Color(red: 0x2F / 255, green: 0x6B / 255, blue: 0x8A / 255)
}

private struct BrandHeader: View {
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "wind")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(Brand.tile, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("风语输入法")
                    .font(.title2.weight(.semibold))
                Text("小鹤音形 · 小鹤双拼 · 全拼，全部在本机完成")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct SetupStep: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(Brand.accent)
                .frame(width: 16)
            Text(text)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct SyncSettingsView: View {
    @State private var folderName = KeyboardSharedStorage.syncFolderName()
    @State private var lastSyncDate = KeyboardSharedStorage.lastSyncDate()
    @State private var isPickingFolder = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("本机分片 ID") {
                    Text(KeyboardSharedStorage.deviceId())
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                LabeledContent("同步文件夹") {
                    Text(folderName ?? "未配置")
                        .foregroundStyle(folderName == nil ? .secondary : .primary)
                }
                if let lastSyncDate {
                    LabeledContent("上次同步") {
                        Text(lastSyncDate.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("同步状态")
            } footer: {
                Text("词频将写入 user_frequency.\(KeyboardSharedStorage.deviceId()).tsv，需在系统键盘设置中开启“允许完全访问”以便键盘与宿主 App 共享词频分片。")
            }

            Section {
                Button("选择同步文件夹（iCloud Drive / 网盘）") {
                    isPickingFolder = true
                }
                if folderName != nil {
                    Button("立即同步") {
                        runSyncNow()
                    }
                    Button("断开同步目录", role: .destructive) {
                        KeyboardSharedStorage.clearSyncFolder()
                        folderName = nil
                        lastSyncDate = nil
                        errorMessage = nil
                        statusMessage = "已断开同步目录，本地数据仍保留。"
                    }
                }
            }

            if let statusMessage {
                Section {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            Section("跨端配置方法") {
                Text("1. 在 Mac 或 Windows 的“风语设置 → 数据同步”中选择同一个网盘文件夹（如 iCloud Drive、OneDrive 或 Syncthing 目录）。")
                Text("2. 在本页面选择同一个文件夹；每次打开风语 App 时会自动拉取远端分片、推送本机分片并按最新时间合并自定义词组。")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .navigationTitle("多端数据同步")
        .fileImporter(
            isPresented: $isPickingFolder,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                guard let url = urls.first else { return }
                do {
                    try KeyboardSharedStorage.saveSyncFolder(url: url)
                    folderName = KeyboardSharedStorage.syncFolderName()
                    runSyncNow()
                } catch {
                    errorMessage = "无法保存同步文件夹权限：\(error.localizedDescription)"
                    statusMessage = nil
                }
            case let .failure(error):
                errorMessage = "选择文件夹失败：\(error.localizedDescription)"
                statusMessage = nil
            }
        }
    }

    private func runSyncNow() {
        do {
            if let report = try KeyboardSharedStorage.synchronizeConfiguredFolder() {
                lastSyncDate = report.timestamp
                errorMessage = nil
                statusMessage = "同步完成：拉取 \(report.pulledRemoteShards) 个远端分片"
                    + (report.pushedLocalShard ? "，已上传本机分片" : "")
                    + (report.mergedCustomWords ? "，已合并自定义词组" : "")
                    + "。"
            } else {
                statusMessage = "请先选择同步文件夹。"
                errorMessage = nil
            }
        } catch {
            errorMessage = "同步失败：\(error.localizedDescription)"
            statusMessage = nil
        }
    }
}
