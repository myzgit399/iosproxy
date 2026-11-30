import SwiftUI

struct ContentView: View {
    @ObservedObject private var state = ProxyState.shared
    @State private var portText = ""
    @State private var allowLan = false
    @State private var alertMessage: String?

    private var port: Int? {
        let value = Int(portText.trimmingCharacters(in: .whitespaces))
        return (value != nil && (1024...65535).contains(value!)) ? value : nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(state.running ? "运行中 · 端口 \(state.port)" : "未运行")
                                .font(.headline)
                            if state.running {
                                let host = allowLan ? NetUtils.localIPv4Address() : "127.0.0.1"
                                Text("代理地址：\(host):\(state.port)")
                                    .font(.system(.body, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                            if let error = state.error {
                                Text("（\(error)）").foregroundStyle(.red)
                            }
                        }
                    } icon: {
                        Image(systemName: state.running ? "checkmark.circle.fill" : "xmark.circle")
                            .foregroundStyle(state.running ? .green : .secondary)
                    }
                }

                Section("配置") {
                    HStack {
                        Text("监听端口")
                        Spacer()
                        TextField("8888", text: $portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 100)
                            .disabled(state.running)
                    }
                    Toggle("允许局域网设备连接（0.0.0.0）", isOn: $allowLan)
                        .disabled(state.running)
                }

                Section {
                    Button {
                        if state.running {
                            ProxyService.shared.stop()
                        } else if let port {
                            ProxyService.shared.start(port: port, allowLan: allowLan)
                        } else {
                            alertMessage = "端口需在 1024 ~ 65535 之间"
                        }
                    } label: {
                        Label(state.running ? "停止代理" : "启动代理",
                              systemImage: state.running ? "stop.circle" : "play.circle.fill")
                    }
                }

                Section("状态") {
                    Label("活动连接：\(state.clients)", systemImage: "link")
                }

                Section("说明") {
                    Text("明文 HTTP 请求会被转发；HTTPS 走 CONNECT 隧道，不解密。应用不记录任何日志或访问历史。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("ProxyServer")
            .onAppear {
                portText = String(ProxyService.shared.savedPort)
                allowLan = ProxyService.shared.savedAllowLan
            }
            .alert("提示", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("好", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }
}
