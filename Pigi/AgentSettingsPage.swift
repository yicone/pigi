import SwiftUI
#if canImport(PigiCore)
import PigiCore
#endif

struct AgentSettingsPage: View {
    let engine: LocalEngine

    @ObservedObject private var service: AgentServiceSettings
    @StateObject private var tokenClipboard: AgentTokenClipboard
    init(engine: LocalEngine = .shared, service: AgentServiceSettings? = nil,
         tokenClipboard: AgentTokenClipboard? = nil) {
        self.engine = engine; self.service = service ?? .shared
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

    @State private var tab = "overview"
    @State private var mailboxSearch = ""
    @State private var mailboxFilter = "全部"
    @State private var showReserved = false
    @State private var batchValue: Bool?
    @State private var batchAccounts: [AgentAccountAccess] = []
    @State private var grantSearch = ""
    @State private var authorizedOnly = true
    @State private var creating = false
    @State private var issuing = false
    @State private var showingInactive = false

    private var filteredAccounts: [AgentAccountAccess] {
        accounts.filter { (mailboxSearch.isEmpty || $0.account.localizedCaseInsensitiveContains(mailboxSearch)) &&
            (mailboxFilter == "全部" || $0.permissions[.read] == (mailboxFilter == "已开启")) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeader(title: "Agent 权限与审计", note: "按邮箱限制本地服务与 MCP。发送邮件始终关闭。")
            HStack {
                ForEach([("overview", "概览"), ("mailboxes", "邮箱上限"), ("callers", "调用方"), ("audit", "审计")], id: \.0) { id, title in
                    Button(title) { tab = id }.tint(tab == id ? .accentColor : .secondary)
                        .accessibilityIdentifier("agent.tab.\(id)")
                        .background(tab == id ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityValue(tab == id ? "已选择" : "")
                }
            }.buttonStyle(.bordered)
            if let failure { Text(failure).foregroundStyle(.red).font(.caption).accessibilityIdentifier("agent.failure") }
            Divider()
            switch tab {
            case "mailboxes": mailboxTab
            case "callers": callerSection
            case "audit": auditTab
            default: overviewTab
            }
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .confirmationDialog("\(batchValue == true ? "开启" : "关闭")筛选结果中 \(batchAccounts.count) 个邮箱的读取？", isPresented: Binding(get: { batchValue != nil }, set: { if !$0 { batchValue = nil } })) {
            Button("确认") {
                guard let value = batchValue else { return }
                let items = batchAccounts
                batchValue = nil
                perform {
                    for item in items {
                        var permissions = item.permissions
                        permissions[.read] = value
                        try await engine.setAgentPermissions(account: item.account, permissions: permissions)
                    }
                }
            }.accessibilityIdentifier("agent.mailbox.confirmBatch")
            Button("取消", role: .cancel) { batchValue = nil }
        } message: {
            Text(batchValue == false ? "调用方将立即失去这些邮箱的访问。" : "调用方仍须拥有各自的邮箱授权。")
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

    private var overviewTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("邮箱读取上限 \(accounts.filter { $0.permissions[.read] }.count)/\(accounts.count)")
                Button("管理 →") { tab = "mailboxes" }
                Spacer()
                Text("调用方启用 \(callers.filter { $0.enabled }.count) · 活跃卡 \(activeCounts.values.reduce(0, +))")
                Button("管理 →") { tab = "callers" }
            }
            if !service.configuration.requireLocalToken {
                Label("免密 v1 已开启：同用户进程无需令牌即可读取当前受上限约束的已开启邮箱。", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.callout)
            }
            serviceSection
            Text("起草和整理权限仅预留；当前服务只提供读取方法。Agent 无法删除邮箱、访问凭据或修改 OAuth client。")
                .font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }

    private var mailboxTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("搜索邮箱", text: $mailboxSearch).accessibilityIdentifier("agent.mailbox.search")
                Picker("状态", selection: $mailboxFilter) {
                    ForEach(["全部", "已开启", "已关闭"], id: \.self) { Text($0) }
                }.frame(width: 150).accessibilityIdentifier("agent.mailbox.filter")
                Menu("对筛选结果") {
                    Button("开启读取") { batchAccounts = filteredAccounts; batchValue = true }
                    Button("关闭读取") { batchAccounts = filteredAccounts; batchValue = false }
                }.disabled(saving || filteredAccounts.isEmpty).accessibilityIdentifier("agent.mailbox.batch")
            }
            HStack { Text("邮箱"); Spacer(); Text("读取"); if showReserved { Text("起草"); Text("整理") } }.font(.caption).foregroundStyle(.secondary)
            if filteredAccounts.isEmpty {
                ContentUnavailableView("暂无匹配邮箱", systemImage: "envelope").accessibilityIdentifier("agent.emptyAccounts")
            } else {
                ScrollView { VStack(spacing: 0) { ForEach(filteredAccounts) { item in
                    HStack {
                        Text(item.account).lineLimit(1).textSelection(.enabled)
                        Spacer()
                        permissionToggle("读取", .read, item).labelsHidden()
                        if showReserved {
                            permissionToggle("起草", .draft, item).labelsHidden()
                            permissionToggle("整理", .organize, item).labelsHidden()
                        }
                    }.frame(minHeight: 24).disabled(saving)
                } } }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Toggle("显示预留能力（起草 / 整理，当前未生效）", isOn: $showReserved)
                .accessibilityIdentifier("agent.mailbox.showReserved")
        }
    }

    private var callerSection: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack {
                ScrollView { VStack(spacing: 8) { ForEach(callers) { caller in
                    Button { selectedCaller = caller.id } label: {
                        HStack {
                            Circle().fill(caller.enabled ? .green : .secondary).frame(width: 6, height: 6)
                            Text(caller.displayName).lineLimit(1)
                            Spacer()
                            Text("\(activeCounts[caller.id] ?? 0)").font(.caption)
                        }
                    }.buttonStyle(.plain).foregroundStyle(selectedCaller == caller.id ? Color.accentColor : Color.primary)
                        .accessibilityIdentifier("agent.caller.select.\(caller.id)")
                } } }.frame(maxHeight: .infinity)
                HStack {
                    Button("+") { creating = true }.accessibilityIdentifier("agent.caller.add")
                        .popover(isPresented: $creating) {
                            VStack {
                                TextField("调用方名称", text: $callerName).accessibilityIdentifier("agent.caller.name")
                                Button("新建调用方") {
                                    let name = callerName.trimmingCharacters(in: .whitespacesAndNewlines)
                                    creating = false
                                    perform {
                                        let caller = try await engine.createAgentCaller(displayName: name)
                                        selectedCaller = caller.id; callerName = ""
                                    }
                                }.disabled(callerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || callerName.utf8.count > 256)
                                    .accessibilityIdentifier("agent.caller.create")
                            }.padding().frame(width: 240)
                        }
                    Button("−") {
                        let id = selectedCaller
                        perform { try await engine.setAgentCallerEnabled(id, enabled: false) }
                    }.disabled(!callers.contains { $0.id == selectedCaller && $0.enabled }).help("停用选中的调用方")
                        .accessibilityIdentifier("agent.caller.disable")
                    Spacer()
                }
            }.frame(width: 170)
            Divider()
            if let caller = callers.first(where: { $0.id == selectedCaller }) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(caller.displayName).font(.headline)
                        Spacer()
                        Toggle("启用", isOn: Binding(get: { caller.enabled }, set: { value in
                            perform { try await engine.setAgentCallerEnabled(caller.id, enabled: value) }
                        })).accessibilityIdentifier("agent.caller.enabled.\(caller.id)")
                        Text("活跃卡 \(activeCounts[caller.id] ?? 0)/2").font(.caption)
                    }
                    Text(caller.id).font(.caption).monospaced().textSelection(.enabled)
                    HStack {
                        TextField("搜索授权邮箱", text: $grantSearch).accessibilityIdentifier("agent.grant.search")
                        Toggle(authorizedOnly ? "已授权" : "全部", isOn: $authorizedOnly)
                            .disabled(loadedCaller != selectedCaller).accessibilityIdentifier("agent.grant.filter")
                    }
                    HStack { Text("邮箱授权"); Spacer(); Text("read"); Text("codes") }.font(.caption)
                    ScrollView { VStack(spacing: 0) { ForEach(accounts.filter { account in
                        (grantSearch.isEmpty || account.account.localizedCaseInsensitiveContains(grantSearch)) &&
                        (!authorizedOnly || grants.contains { $0.account == account.account && ($0.canRead || $0.canCodes) })
                    }) { account in
                        HStack {
                            Text(account.account).lineLimit(1)
                            Spacer()
                            if !account.permissions[.read] {
                                Text("⚠ 上限关闭").font(.caption2).foregroundStyle(.orange).help("全局读取关闭时此授权不生效")
                            }
                            grantToggle("read", account: account.account, codes: false).labelsHidden()
                            grantToggle("codes", account: account.account, codes: true).labelsHidden()
                        }.frame(minHeight: 24)
                    } } }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    HStack {
                        Text("访问卡").font(.headline)
                        Spacer()
                        Button("签发新卡…") { issuing = true }
                            .disabled(!caller.enabled || (activeCounts[caller.id] ?? 0) >= 2).accessibilityIdentifier("agent.token.issue")
                    }
                    if (activeCounts[caller.id] ?? 0) >= 2 {
                        Text("已有 2 张活跃卡，请先吊销旧卡再签发。").font(.caption).accessibilityIdentifier("agent.token.limit")
                    }
                    ScrollView {
                        VStack(alignment: .leading) {
                            ForEach(tokens.filter { $0.isActive() }) { token in tokenRow(token) }
                            Button {
                                showingInactive.toggle()
                            } label: {
                                Label("已失效 \(tokens.filter { !$0.isActive() }.count) 张",
                                      systemImage: showingInactive ? "chevron.down" : "chevron.right")
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("agent.tokens.inactive")
                            .accessibilityValue(showingInactive ? "已展开" : "已折叠")
                            if showingInactive {
                                ForEach(tokens.filter { !$0.isActive() }) { token in tokenRow(token) }
                            }
                        }
                    }.frame(maxHeight: 100)
                }
                .sheet(isPresented: $issuing) {
                    VStack(spacing: 16) {
                        Text("签发访问卡").font(.headline)
                        Toggle("设置到期时间", isOn: $expiring).accessibilityIdentifier("agent.token.expiring")
                        if expiring { DatePicker("到期", selection: $expiry, in: Date()..., displayedComponents: [.date, .hourAndMinute]) }
                        HStack {
                            Button("取消") { issuing = false }
                            Button("签发") {
                                let id = caller.id
                                issuing = false
                                perform { plaintext = try await engine.issueAgentToken(callerID: id, expiresAt: expiring ? Int(expiry.timeIntervalSince1970 * 1000) : nil) }
                            }.accessibilityIdentifier("agent.token.confirmIssue")
                        }
                    }.padding(24).frame(width: 380)
                }
            } else { ContentUnavailableView("暂无调用方", systemImage: "person.crop.circle") }
        }.disabled(saving)
        .onChange(of: selectedCaller) { _, _ in grantSearch = ""; showingInactive = false }
    }

    private func tokenRow(_ token: AgentToken) -> some View {
        HStack {
            Text(token.id).monospaced().textSelection(.enabled)
            Text("创建 \(cardTimestamp(token.createdAt)) · 到期 \(token.expiresAt.map(cardTimestamp) ?? "不过期")")
                .lineLimit(1).minimumScaleFactor(0.8).help("创建：\(timestamp(token.createdAt)) · 到期：\(token.expiresAt.map(timestamp) ?? "不过期")")
            Text(token.revokedAt != nil ? "已吊销" : token.isActive() ? "活跃" : "已过期").accessibilityIdentifier("agent.token.status.\(token.id)")
            if token.isActive() {
                Button("吊销", role: .destructive) { revoking = token }.accessibilityIdentifier("agent.token.revoke.\(token.id)")
            }
        }.font(.caption2)
    }

    private var auditTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("调用方", selection: $auditCaller) {
                    Text("全部调用方").tag("")
                    Text("免密 v1").tag("local-uid-legacy")
                    ForEach(callers) { Text($0.displayName).tag($0.id) }
                }.accessibilityIdentifier("agent.audit.callerFilter")
                Picker("结果", selection: $auditResult) {
                    Text("全部结果").tag("")
                    ForEach(["allowed", "unauthorized", "permission_denied", "invalid_request", "method_not_found", "too_large", "timeout", "internal_error", "rate_limited", "audit_unavailable", "started"], id: \.self) { Text($0).tag($0) }
                }.accessibilityIdentifier("agent.audit.resultFilter")
                Button("刷新") { Task { await reload() } }.accessibilityIdentifier("agent.refresh")
            }
            Text("仅记录本机密钥摘要，不保存邮件内容、凭据、原始参数或错误详情。")
                .font(.caption).foregroundStyle(.secondary).help("账号、目标与参数均为本机密钥摘要；MCP 工具调用日志单独记录传输结果。")
            if actions.isEmpty { ContentUnavailableView("暂无记录", systemImage: "list.bullet").accessibilityIdentifier("agent.emptyAudit") }
            ScrollView { VStack(spacing: 0) { ForEach(actions) { action in
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("id: \(action.id) · ts: \(action.ts) · caller_id: \(action.callerID ?? "—") · token_kid: \(action.tokenKid ?? "—")")
                        Text("tool: \(action.tool) · transport: \(action.transport) · result: \(action.result) · reason_code: \(action.reasonCode ?? "—")")
                        hashRow("账号", action.account ?? "全部 / 无")
                        hashRow("目标", action.target ?? "无")
                        hashRow("参数", action.argsHash)
                    }.font(.caption2).textSelection(.enabled)
                } label: {
                    HStack {
                        Text(timestamp(action.ts))
                        Text(action.callerID == "local-uid-legacy" ? "免密 v1" : callers.first { $0.id == action.callerID }?.displayName ?? String((action.callerID ?? "—").prefix(8))).lineLimit(1)
                        Text(action.tool).monospaced().lineLimit(1)
                        Spacer()
                        Text(action.transport)
                        Circle().fill(action.result == "allowed" ? .green : ["unauthorized", "permission_denied", "invalid_request", "rate_limited"].contains(action.result) ? .orange : .red)
                            .frame(width: 8, height: 8).accessibilityLabel(action.result).accessibilityIdentifier("agent.audit.result.\(action.id)")
                    }.font(.caption).frame(height: 20)
                }.accessibilityIdentifier("agent.audit.row.\(action.id)")
            } } }.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Button("上一页") { offset = max(0, offset - 100); Task { await reload() } }.disabled(offset == 0).accessibilityIdentifier("agent.previous")
                Spacer()
                Text("第 \(offset / 100 + 1) 页").accessibilityIdentifier("agent.page")
                Spacer()
                Button("下一页") { offset += 100; Task { await reload() } }.disabled(actions.count < 100).accessibilityIdentifier("agent.next")
            }
        }
    }

    private func hashRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text("\(title)：\(value.count > 16 ? String(value.prefix(6)) + "…" + String(value.suffix(6)) : value)").monospaced().help(value)
            Text(value).font(.caption2).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Button("复制完整摘要") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
        }
    }

    private func cardTimestamp(_ value: Int) -> String {
        Date(timeIntervalSince1970: Double(value) / 1000).formatted(.dateTime.year(.twoDigits).month(.twoDigits).day(.twoDigits).hour().minute())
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
            // Initialize once per selection, after loading; later saves preserve the user's filter.
            if loadedCaller != id {
                authorizedOnly = nextGrants.contains { $0.canRead || $0.canCodes }
            }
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
