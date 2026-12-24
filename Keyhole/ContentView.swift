import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var model = ProbeModel()
    @State private var showImporter = false
    @State private var importError: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 12) {
                            Image(systemName: "lock.shield.fill")
                                .font(.title2)
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("RSD Untrusted")
                                    .font(.title3.weight(.semibold))
                                Text("通过 RPPairing 隧道验证 lockdown.remote.untrusted")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Text(model.summary)
                            .font(.body)
                            .foregroundStyle(.secondary)

                        Button {
                            model.run()
                        } label: {
                            Label(model.isRunning ? "正在验证" : "开始验证", systemImage: "play.fill")
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(model.isRunning || model.pairingData == nil)

                        if model.isRunning {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("正在与 RSD 和 lockdownd 通信")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }

                Section {
                    Button {
                        showImporter = true
                    } label: {
                        Label(model.pairingName == nil ? "导入 RPPairing 文件" : "更换 RPPairing 文件",
                              systemImage: "doc.badge.plus")
                    }

                    LabeledContent("当前文件", value: model.pairingName ?? "未导入")
                    if model.pairingName != nil {
                        LabeledContent("状态", value: "已载入")
                    }
                } header: {
                    Text("配对文件")
                } footer: {
                    Text("需要先开启 LocalDevVPN 或 3uFPSync 内置回环；隧道目标是 10.7.0.1:49152。")
                }

                Section("步骤") {
                    ForEach(model.steps) { step in
                        StepRow(step: step)
                    }
                }

                Section("日志") {
                    if model.logs.isEmpty {
                        Text("暂无日志")
                            .foregroundStyle(.secondary)
                    } else {
                        Text(model.logs.joined(separator: "\n"))
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 4)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Keyhole")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = model.logs.joined(separator: "\n")
                    } label: {
                        Label("复制日志", systemImage: "doc.on.doc")
                    }
                    .disabled(model.logs.isEmpty)
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [UTType(filenameExtension: "plist") ?? .data]
            ) { result in
                switch result {
                case .success(let url):
                    model.importPairing(from: url)
                case .failure(let error):
                    importError = error.localizedDescription
                }
            }
            .alert("导入失败", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(importError ?? "")
            }
        }
    }
}

private struct StepRow: View {
    let step: ProbeStep

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.title)
                if !step.detail.isEmpty {
                    Text(step.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var symbol: String {
        switch step.status {
        case .pending: return "circle"
        case .running: return "arrow.triangle.2.circlepath"
        case .passed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .info: return "info.circle"
        }
    }

    private var tint: Color {
        switch step.status {
        case .pending: return .secondary
        case .running: return .accentColor
        case .passed: return .green
        case .failed: return .red
        case .info: return .secondary
        }
    }
}
