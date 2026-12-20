import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ExportCertificateView: View {
    @ObservedObject var model: AppModel
    let host: ManagedApp
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var errorMessage: String?
    @State private var isExporting = false

    private var palette: ThemePalette { ThemePalette(colorScheme: colorScheme) }

    var body: some View {
        Form {
            Section("导出密码") {
                SecureField("设置临时密码", text: $password)
                SecureField("确认临时密码", text: $confirmPassword)
                Text("导出的 .p12 文件包含当前开发团队的签名私钥，必须使用密码保护。导入 LiveContainer 时请输入相同密码，以启用 JIT-less 模式。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("证书范围") {
                LabeledContent("宿主应用", value: host.name)
                LabeledContent("开发团队 ID") {
                    Text(host.teamID)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                Text("后续为 LiveContainer 自动续签时请保持同一张证书；若证书轮换，需重新导出并导入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .safeAreaBar(edge: .top) {
            HStack(spacing: 12) {
                Image(systemName: "key.horizontal")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(.tint)
                    .frame(width: 40, height: 40)
                    .glassEffect(
                        .regular.tint(Color.accentColor.opacity(palette.glassTintOpacity)),
                        in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("导出 JIT-less 签名证书")
                        .font(.title3.weight(.semibold))
                    Text("供 LiveContainer 在设备端签名客体应用使用。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 10)
        }
        .safeAreaBar(edge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .themedWarningSurface(cornerRadius: 10, palette: palette)
                }
                HStack {
                    Spacer()
                    GlassEffectContainer(spacing: 0) {
                        HStack(spacing: 8) {
                            Button("取消") { dismiss() }
                                .buttonStyle(.glass)
                                .buttonBorderShape(.capsule)
                                .keyboardShortcut(.cancelAction)
                                .disabled(isExporting)

                            Button(isExporting ? "正在导出…" : "导出 .p12…") {
                                Task { await performExport() }
                            }
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .keyboardShortcut(.defaultAction)
                            .disabled(isExporting)
                        }
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(width: 500, height: 390)
        .interactiveDismissDisabled(isExporting)
    }

    private func performExport() async {
        errorMessage = nil
        let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "请设置非空的临时密码。"
            return
        }
        guard password == confirmPassword else {
            errorMessage = "两次输入的密码不一致，请重新确认。"
            return
        }
        isExporting = true
        defer { isExporting = false }
        do {
            let data = try await model.exportHostCertificate(host: host, password: trimmed)
            let panel = NSSavePanel()
            panel.title = "保存 LiveContainer 签名证书"
            panel.allowedContentTypes = [UTType(filenameExtension: "p12") ?? .pkcs12]
            panel.nameFieldStringValue = "\(host.teamID)-LiveContainer.p12"
            guard panel.runModal() == .OK, let destination = panel.url else { return }
            try data.write(to: destination, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            password = ""
            confirmPassword = ""
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
