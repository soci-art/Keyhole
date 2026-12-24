import SwiftUI

struct ContentView: View {
    @StateObject private var model = ProbeModel()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(model.summary)
                            .font(.headline)
                        Text("测试 lockdownd 的直连、路径穿越与 IsHostTrusted 绕过。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)

                    Button {
                        model.run()
                    } label: {
                        Label(model.isRunning ? "正在运行" : "开始测试", systemImage: "play.fill")
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isRunning)

                    if model.isRunning {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在与 lockdownd 通信")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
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
        }
    }
}

private struct StepRow: View {
    let step: ProbeStep

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: 22)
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
