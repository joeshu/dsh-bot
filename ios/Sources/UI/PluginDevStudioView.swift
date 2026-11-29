import SwiftUI

/// Batch 3 — Feature 3: Plugin Developer Studio
/// Scaffolds pure-JS DSH/Cordis 4.2 plugins from template, runs in-app smoke tests,
/// and validates/packages SHA-512 release manifests (marketplace submission hook reserved).
public struct PluginDevStudioView: View {
    @ObservedObject var host: LocalAgentHost
    @State private var pluginName = "my-ios-tool"
    @State private var pluginDesc = "自定义纯 JS DSH 工具插件"
    @State private var pluginVersion = "0.1.0"
    @State private var toolsCSV = "hello_tool, format_note"
    @State private var localDirPath = ""
    @State private var generatedPreview = ""
    @State private var smokeReport = ""
    @State private var packageReport = ""
    @State private var isWorking = false

    public init(host: LocalAgentHost) {
        self.host = host
    }

    public var body: some View {
        List {
            Section("1. 从模板生成纯 JS 插件骨架") {
                TextField("插件包名（如 my-ios-tool）", text: $pluginName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("功能描述", text: $pluginDesc)
                TextField("版本号（SemVer）", text: $pluginVersion)
                    .textInputAutocapitalization(.never)
                TextField("工具名称列表（逗号分隔）", text: $toolsCSV)
                    .textInputAutocapitalization(.never)

                DSActionButton("生成插件模板", icon: "hammer.fill", variant: .prominent, isLoading: isWorking) {
                    Task {
                        isWorking = true
                        let tools = toolsCSV.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                        let outDir = FileManager.default.temporaryDirectory
                            .appendingPathComponent("dsbot-plugin-dev-\(pluginName)", isDirectory: true).path
                        let res = await host.scaffoldLocalPlugin(
                            name: pluginName,
                            description: pluginDesc,
                            version: pluginVersion,
                            tools: tools,
                            outputDir: outDir
                        )
                        localDirPath = outDir
                        generatedPreview = res
                        isWorking = false
                        DSHaptics.notify(.success)
                    }
                }
                if !generatedPreview.isEmpty {
                    Text(generatedPreview)
                        .font(DSTheme3.monoFootnote)
                        .foregroundStyle(DSTheme3.activeTeal)
                }
            }

            Section("2. App 内加载与冒烟测试") {
                TextField("本地插件目录路径", text: $localDirPath)
                    .font(DSTheme3.monoFootnote)
                    .textInputAutocapitalization(.never)
                DSActionButton("运行插件冒烟测试", icon: "play.circle.fill", variant: .glass) {
                    Task {
                        smokeReport = await host.smokeTestLocalPlugin(pluginDir: localDirPath)
                        DSHaptics.impact(.medium)
                    }
                }
                if !localDirPath.isEmpty {
                    DSActionButton("加载到本机插件管理器", icon: "puzzlepiece.extension.fill", variant: .chip) {
                        Task {
                            await host.installLocalPlugin(from: URL(fileURLWithPath: localDirPath))
                            smokeReport = "已提交至 ios-plugin-manager 本地安装流程"
                        }
                    }
                }
                if !smokeReport.isEmpty {
                    Text(smokeReport)
                        .font(DSTheme3.monoFootnote)
                        .foregroundStyle(.primary)
                }
            }

            Section("3. 本地打包与市场发布校验（上架接口预留）") {
                DSActionButton("校验清单并生成 SHA-512 发布包", icon: "shippingbox.fill", variant: .glass) {
                    Task {
                        packageReport = await host.packageLocalPluginRelease(pluginDir: localDirPath)
                        DSHaptics.notify(.success)
                    }
                }
                if !packageReport.isEmpty {
                    Text(packageReport)
                        .font(DSTheme3.monoFootnote)
                        .foregroundStyle(DSTheme3.brandAdaptive)
                }
                Text("说明：已完成本地纯 JS 校验、SemVer 检查与 SHA-512 摘要生成；远端市场上架接口（marketplaceEndpoint）预留待后续接通。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("插件开发工作室")
    }
}
