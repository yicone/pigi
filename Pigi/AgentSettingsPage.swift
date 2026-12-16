import SwiftUI
#if canImport(PigiCore)
import PigiCore
#endif

struct AgentSettingsPage: View {
    let engine: LocalEngine

    @ObservedObject private var service: AgentServiceSettings
    @StateObject private var tokenClipboard: AgentTokenClipboard
    init(engine: LocalEngine = .shared, service: AgentServiceSettings = .shared,
         tokenClipboard: AgentTokenClipboard? = nil) {
        self.engine = engine; self.service = service
        _tokenClipboard = StateObject(wrappedValue: tokenClipboard ?? AgentTokenClipboard())
    }
    @State private var callers: [AgentCaller] = []
    @State private var selectedCaller = ""
    @State private var loadedCaller = ""
    @State private var callerName = ""
    @State private var grants: [AgentCallerGrant] = []
    @State private var tokens: [AgentToken] = []
    @State private var activeCounts: [String: Int] = [:]
    @State private var plaintext: String?
    @State private var copied = false
    @State private var expiring = false
    @State private var expiry = Date().addingTimeInterval(86400 * 30)
    @State private var revoking: AgentToken?
    @State private var auditCaller = ""
    @State private var auditResult = ""
    @State private var port = ""

    @State private var accounts: [AgentAccountAccess] = []
    @State private var actions: [AgentAction] = []
    @State private var failure: String?
    @State private var saving = false
    @State private var offset = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "Agent 权限与审计", note: "按邮箱限制本地服务与 MCP。发送邮件始终关闭。")
                Text("默认允许读取与起草，整理默认关闭。起草和整理权限仅预留；当前服务只提供读取方法。Agent 无法删除邮箱、访问凭据或修改 OAuth client。")
                    .font(.caption).foregroundStyle(.secondary)
                if accounts.isEmpty { Text("暂无邮箱").foregroundStyle(.secondary).accessibilityIdentifier("agent.emptyAccounts") }
                ForEach(accounts) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.account).font(.headline).textSelection(.enabled)
                        HStack {
                            permissionToggle("读取", .read, item)
                            permissionToggle("起草", .draft, item)
                            permissionToggle("整理", .organize, item)
                        }
                        .disabled(saving)
                    }
                }
                Divider()
                serviceSection
                Divider()
                callerSection
                Divider()
                HStack {
                    Text("动作审计").font(.headline)
                    Spacer()
                    Button("刷新") { Task { await reload() } }.accessibilityIdentifier("agent.refresh")
                }
                Text("账号、目标与参数均为本机密钥摘要，不保存邮件内容、凭据、原始参数或错误详情。MCP 的工具调用日志仍单独记录传输结果。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Picker("调用方筛选", selection: $auditCaller) {
                        Text("全部调用方").tag("")
                        Text("本机免密 v1").tag("local-uid-legacy")
                        ForEach(callers) { Text($0.displayName).tag($0.id) }
                    }.accessibilityIdentifier("agent.audit.callerFilter")
                    Picker("结果筛选", selection: $auditResult) {
                        Text("全部结果").tag("")
                        ForEach(["allowed", "unauthorized", "permission_denied", "invalid_request", "method_not_found", "too_large", "timeout", "internal_error", "rate_limited", "audit_unavailable", "started"], id: \.self) { Text($0).tag($0) }
                    }.accessibilityIdentifier("agent.audit.resultFilter")
                }
                if let failure { Text(failure).foregroundStyle(.red).font(.caption).accessibilityIdentifier("agent.failure") }
                if actions.isEmpty { Text("暂无记录").foregroundStyle(.secondary).accessibilityIdentifier("agent.emptyAudit") }
                ForEach(actions) { action in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(Date(timeIntervalSince1970: Double(action.ts) / 1000), style: .date)
                            Text(Date(timeIntervalSince1970: Double(action.ts) / 1000), style: .time)
                            Text(action.tool).monospaced()
                            Spacer()
                            Text(action.result).monospaced().accessibilityIdentifier("agent.audit.result.\(action.id)")
                        }
                        Text("caller_id: \(action.callerID ?? "—") · token_kid: \(action.tokenKid ?? "—")\ntransport: \(action.transport) · reason_code: \(action.reasonCode ?? "—")")
                            .font(.caption2).monospaced().textSelection(.enabled)
                        Text("账号：\(action.account ?? "全部 / 无")\n目标：\(action.target ?? "无")\n参数：\(action.argsHash)")
                            .font(.caption2).monospaced().foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Divider()
                    }
                    .font(.caption)
                }
                HStack {
                    Button("上一页") { offset = max(0, offset - 100); Task { await reload() } }
                        .disabled(offset == 0).accessibilityIdentifier("agent.previous")
                    Text("第 \(offset / 100 + 1) 页").font(.caption).accessibilityIdentifier("agent.page")
                    Button("下一页") { offset += 100; Task { await reload() } }
                        .disabled(actions.count < 100).accessibilityIdentifier("agent.next")
                }
            }
            .padding(32)
        }
        .onDisappear { tokenClipboard.clear(); plaintext = nil }
        .task { port = String(service.configuration.httpPort); await reload() }
        .onChange(of: selectedCaller) { _, _ in loadedCaller = ""; grants = []; tokens = []; Task { await reloadSelected() } }
        .onChange(of: auditCaller) { _, _ in offset = 0; Task { await reload() } }
        .onChange(of: auditResult) { _, _ in offset = 0; Task { await reload() } }
        .sheet(isPresented: Binding(get: { plaintext != nil }, set: { if !$0 { tokenClipboard.clear(); plaintext = nil } }), onDismiss: { tokenClipboard.clear(); plaintext = nil; copied = false }) {
            VStack(alignment: .leading, spacing: 16) {
                Text("新卡仅显示这一次").font(.headline)
                Text("关闭后无法再次查看。复制内容会在关闭或 30 秒后清除；请及时粘贴到安全配置中。")
                // No text selection: copying is an explicit action; this value never enters metadata or audit.
                Text(plaintext ?? "").font(.system(.body, design: .monospaced)).accessibilityIdentifier("agent.token.once")
                HStack {
                    Button(copied ? "已复制" : "复制令牌") {
                        guard let plaintext else { return }
                        tokenClipboard.copy(plaintext)
                        copied = true
                    }.accessibilityIdentifier("agent.token.copy")
                    Button("关闭") { tokenClipboard.clear(); plaintext = nil; copied = false }.accessibilityIdentifier("agent.token.close")
                }
            }.padding(24).frame(width: 600)
        }
        .alert("吊销此卡？调用方将立即失去此卡的访问权。", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } })) {
            Button("确认吊销", role: .destructive) {
                guard let token = revoking else { return }
                revoking = nil
                perform { try await engine.revokeAgentToken(kid: token.id) }
            }.accessibilityIdentifier("agent.token.confirmRevoke")
            Button("取消", role: .cancel) { revoking = nil }
        }
    }

    private var serviceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("入口与门禁").font(.headline)
            Toggle("本机 agent.sock 强制令牌（关闭免密 v1）", isOn: Binding(
                get: { service.configuration.requireLocalToken },
                set: { value in var config = service.configuration; config.requireLocalToken = value; saveService(config) }
            )).accessibilityIdentifier("agent.service.requireToken")
            Toggle("本地 HTTP 入口（仅 127.0.0.1）", isOn: Binding(
                get: { service.configuration.httpEnabled },
                set: { value in var config = service.configuration; config.httpEnabled = value; saveService(config) }
            )).accessibilityIdentifier("agent.service.http")
            HStack {
                TextField("端口（1–65535）", text: $port).frame(width: 160).accessibilityIdentifier("agent.service.port")
                Button("保存端口") {
                    guard let value = Int(port), (1...65535).contains(value) else { failure = "端口必须为 1–65535。"; return }
                    var config = service.configuration; config.httpPort = value; saveService(config)
                }.accessibilityIdentifier("agent.service.savePort")
            }
            Text("HTTP 默认关闭，必须携带令牌；可供 tailscale serve --https 反代。请自行配置反代。发信永久关闭。")
                .font(.caption).foregroundStyle(.secondary)
            if service.failed { Text("入口启动或切换失败，请检查端口后重试。").foregroundStyle(.red) }
        }
    }

    private var callerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("调用方与访问卡").font(.headline)
            HStack {
                TextField("调用方名称", text: $callerName).accessibilityIdentifier("agent.caller.name")
                Button("新建调用方") {
                    let name = callerName.trimmingCharacters(in: .whitespacesAndNewlines)
                    perform {
                        let caller = try await engine.createAgentCaller(displayName: name)
                        selectedCaller = caller.id; callerName = ""
                    }
                }.disabled(callerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || callerName.utf8.count > 256)
                    .accessibilityIdentifier("agent.caller.create")
            }
            if callers.isEmpty { Text("暂无调用方").foregroundStyle(.secondary) }
            ForEach(callers) { caller in
                HStack {
                    Button { selectedCaller = caller.id } label: {
                        VStack(alignment: .leading) {
                            Text(caller.displayName).font(.headline)
                            Text(caller.id).font(.caption).monospaced()
                        }
                    }.buttonStyle(.bordered).tint(selectedCaller == caller.id ? .accentColor : .secondary)
                        .accessibilityIdentifier("agent.caller.select.\(caller.id)")
                    Text("活跃卡 \(activeCounts[caller.id] ?? 0)/2")
                    Spacer()
                    Toggle("启用", isOn: Binding(get: { caller.enabled }, set: { value in
                        perform { try await engine.setAgentCallerEnabled(caller.id, enabled: value) }
                    })).accessibilityIdentifier("agent.caller.enabled.\(caller.id)")
                }
            }
            if let caller = callers.first(where: { $0.id == selectedCaller }) {
                Text("\(caller.displayName) · 邮箱能力").font(.headline)
                Text("以下授权受上方全局邮箱「读取」开关约束。read 不包含 codes；仅需验证码时只勾选 codes。发信永久关闭。")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(accounts) { account in
                    HStack {
                        Text(account.account).textSelection(.enabled)
                        Spacer()
                        grantToggle("读取邮件 (read)", account: account.account, codes: false)
                        grantToggle("仅验证码 (codes)", account: account.account, codes: true)
                    }
                }
                HStack {
                    Toggle("设置到期时间", isOn: $expiring).accessibilityIdentifier("agent.token.expiring")
                    if expiring { DatePicker("到期", selection: $expiry, in: Date()..., displayedComponents: [.date, .hourAndMinute]) }
                    Button("签发新卡（Token）") {
                        let callerID = caller.id
                        perform {
                            plaintext = try await engine.issueAgentToken(callerID: callerID, expiresAt: expiring ? Int(expiry.timeIntervalSince1970 * 1000) : nil)
                        }
                    }.disabled(!caller.enabled || (activeCounts[caller.id] ?? 0) >= 2)
                        .accessibilityIdentifier("agent.token.issue")
                }
                if (activeCounts[caller.id] ?? 0) >= 2 {
                    Text("已有 2 张活跃卡，请先吊销旧卡再签发。").foregroundStyle(.secondary).accessibilityIdentifier("agent.token.limit")
                }
                ForEach(tokens) { token in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("kid: \(token.id)").monospaced()
                            Text("创建：\(timestamp(token.createdAt)) · 到期：\(token.expiresAt.map(timestamp) ?? "不过期")")
                            Text(token.revokedAt != nil ? "已吊销" : token.isActive() ? "活跃" : "已过期")
                                .accessibilityIdentifier("agent.token.status.\(token.id)")
                        }.font(.caption).textSelection(.enabled)
                        Spacer()
                        if token.isActive() {
                            Button("吊销", role: .destructive) { revoking = token }
                                .accessibilityIdentifier("agent.token.revoke.\(token.id)")
                        }
                    }
                }
            }
        }.disabled(saving)
    }

    private func timestamp(_ value: Int) -> String {
        Date(timeIntervalSince1970: Double(value) / 1000).formatted(date: .abbreviated, time: .shortened)
    }

    private func grantToggle(_ title: String, account: String, codes: Bool) -> some View {
        let grant = grants.first { $0.account == account && $0.callerID == selectedCaller } ?? .init(callerID: selectedCaller, account: account)
        return Toggle(title, isOn: Binding(get: { codes ? grant.canCodes : grant.canRead }, set: { value in
            var updated = grant
            if codes { updated.canCodes = value } else { updated.canRead = value }
            perform { try await engine.setAgentCallerGrant(updated) }
        })).disabled(loadedCaller != selectedCaller).accessibilityIdentifier("agent.grant.\(codes ? "codes" : "read").\(account)")
    }

    private func saveService(_ config: AgentServiceSettings.Configuration) {
        do { try service.update(config); port = String(config.httpPort); failure = nil }
        catch { port = String(service.configuration.httpPort); failure = "入口设置失败；未保存更改，请检查端口或重试。" }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        saving = true
        Task {
            defer { saving = false }
            do { try await operation(); await reload() }
            catch { failure = "操作失败，请检查输入或刷新后重试。" }
        }
    }

    private func reloadSelected() async {
        let id = selectedCaller
        do {
            let nextGrants = try await engine.agentCallerGrants(callerID: id)
            let nextTokens = try await engine.agentTokens(callerID: id)
            guard id == selectedCaller else { return }
            grants = nextGrants; tokens = nextTokens; loadedCaller = id
        } catch { failure = "调用方加载失败，请重试。" }
    }

    private func permissionToggle(_ title: String, _ capability: AgentCapability, _ item: AgentAccountAccess) -> some View {
        Toggle(title, isOn: Binding(get: { item.permissions[capability] }, set: { value in
            saving = true
            var permissions = item.permissions
            permissions[capability] = value
            Task {
                do {
                    try await engine.setAgentPermissions(account: item.account, permissions: permissions)
                    await reload()
                } catch { failure = "权限保存失败，请重试。" }
                saving = false
            }
        })).accessibilityIdentifier("agent.\(capability.rawValue).\(item.account)")
    }

    private func reload() async {
        do {
            accounts = try await engine.agentAccountAccess()
            callers = try await engine.agentCallers()
            for caller in callers {
                activeCounts[caller.id] = try await engine.agentTokens(callerID: caller.id).filter { $0.isActive() }.count
            }
            if !callers.contains(where: { $0.id == selectedCaller }) { selectedCaller = callers.first?.id ?? "" }
            await reloadSelected()
            actions = try await engine.agentActions(offset: offset, callerID: auditCaller.isEmpty ? nil : auditCaller, result: auditResult.isEmpty ? nil : auditResult)
            failure = nil
        } catch { failure = "权限或审计加载失败，请重试。" }
    }
}
