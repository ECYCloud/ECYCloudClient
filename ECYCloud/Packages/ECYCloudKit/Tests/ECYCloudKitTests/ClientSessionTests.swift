import CryptoKit
import Foundation
import Observation
import Security
import Testing
@testable import ECYCloudKit

private enum Fixture {
    static let endpoints = try! PanelEndpoints(site: "https://site.example.test", config: "https://config.example.test")
    static let device = DeviceInfo(id: "synthetic-device", name: "测试设备", model: "iPhone", os: "iOS 17.0", platform: "iOS", version: "Pre 0.1.1")
    static let profile = #"""
    {"id":7,"email":"member@example.test","user_name":"测试账户","class":2,
     "class_expire":"2099-01-01 00:00:00","expire_in":"2099-01-01 00:00:00",
     "upload":100,"download":300,"transfer_enable":1000,"last_day_t":150,
     "node_speedlimit":100,"node_connector":3,"online_client_count":1,"money":12.5,
     "traffic_reset":"每月重置","plan":null,"config_revision":"revision-1",
     "api_origin":"https://config.example.test","site_origin":"https://site.example.test"}
    """#
    static let catalog = #"""
    {"revision":"revision-1","config":{"proxies":[],"proxy-providers":{
      "ecy-panel-nodes":{"type":"file","path":"ecy-panel-nodes.json","payload":[{"name":"node-12","type":"ss","password":"discarded-secret"}]}},
      "proxy-groups":[{"name":"主节点","type":"select","use":["ecy-panel-nodes"]}],"rules":["MATCH,主节点"]},
     "node_labels":{"node-12":"测试节点"},"offline_authorization":{"issued_at":\#(fetchedAt)}}
    """#
    static let fetchedAt = Int(Date().timeIntervalSince1970)
    static let options = #"{"reg_mode":"open","enable_change_email":true,"enable_kill":true,"enable_password_change_reset_subscription":false,"email_verify":true,"api_origin":"https://config.example.test","site_origin":"https://site.example.test"}"#
    static let login = #"{"token":"synthetic-token","expires_at":"2099-01-01T00:00:00+00:00","user":\#(profile)}"#

    static func status(_ enable: Int = 1) -> String {
        #"{"enable":\#(enable),"email":"member@example.test","deletion_time":null,"ban_reason":"合成原因","ban_time_text":null,"support_email":"support@example.test"}"#
    }

    static func response(_ json: String) -> HTTPResult {
        HTTPResult(data: Data(#"{"ret":1,"data":\#(json)}"#.utf8), status: 200)
    }

    static var stored: StoredSession {
        StoredSession(token: "synthetic-token", expiresAt: Date(timeIntervalSince1970: 4_070_908_800),
                      email: "member@example.test", userID: 7, endpoints: endpoints)
    }
}

private actor FakeTransport: HTTPTransport {
    struct Step: Sendable {
        let path: String
        let result: Result<HTTPResult, ClientError>
        var paused = false
        // 新地址探测在后台跑，与同一流程里的后续请求先后不定：只认领不带设备头的探测请求，按主机与路径匹配，不占顺序
        var probeHost: String? = nil
    }

    private var steps: [Step]
    private var requests: [URLRequest] = []
    private var pending: CheckedContinuation<Void, Never>?
    private var observers: [CheckedContinuation<Void, Never>] = []

    init(_ steps: [Step]) { self.steps = steps }

    func send(_ request: URLRequest) async throws -> HTTPResult {
        requests.append(request)
        let probe = request.value(forHTTPHeaderField: "X-Device-Name") == nil
            ? steps.firstIndex(where: { $0.probeHost == request.url!.host && request.url!.path == "/api/client/v1\($0.path)" }) : nil
        guard let index = probe ?? steps.firstIndex(where: { $0.probeHost == nil }) else {
            Issue.record("收到未预期的请求：\(request.url!.host ?? "")\(request.url!.path)")
            throw ClientError.network
        }
        let step = steps.remove(at: index)
        #expect(request.url!.path == "/api/client/v1\(step.path)")
        if step.paused {
            await withCheckedContinuation { continuation in
                pending = continuation
                observers.forEach { $0.resume() }
                observers.removeAll()
            }
        }
        return try step.result.get()
    }

    func waitUntilPaused() async {
        if pending != nil { return }
        await withCheckedContinuation { observers.append($0) }
    }

    func resume() { pending?.resume(); pending = nil }
    func recorded() -> [URLRequest] { requests }
}

@MainActor
private final class MemoryVault: CredentialVault {
    var logoutPending = false
    var endpoints: PanelEndpoints?
    var value: StoredSession?
    var remembered: RememberedLogin?
    func loadRemembered() throws -> RememberedLogin? { remembered }
    func saveRemembered(_ login: RememberedLogin) throws { remembered = login }
    func clearRemembered() throws { remembered = nil }
    var failSave = false
    var failClear = false
    var failLoad = false
    var saveAttempts = 0
    func load() throws -> StoredSession? {
        if failLoad { throw ClientError.keychain(-1) }
        return value
    }
    func save(_ session: StoredSession) throws {
        saveAttempts += 1
        if failSave { throw ClientError.keychain(-1) }
        value = session
    }
    func clear() throws {
        if failClear { throw ClientError.keychain(-1) }
        value = nil
    }
}

private func reply(_ path: String, _ json: String, paused: Bool = false) -> FakeTransport.Step {
    .init(path: path, result: .success(Fixture.response(json)), paused: paused)
}

private func probe(_ host: String, _ path: String, reachable: Bool) -> FakeTransport.Step {
    .init(path: path, result: reachable ? .success(HTTPResult(data: Data(#"{"ret":0,"msg":"缺少访问令牌"}"#.utf8), status: 401))
                                         : .failure(.networkFailure(URLError.cannotConnectToHost.rawValue)), probeHost: host)
}

private func failure(_ path: String, status: Int, code: Int = 0, retry: Int? = nil) -> FakeTransport.Step {
    .init(path: path, result: .success(HTTPResult(
        data: Data(#"{"ret":\#(code),"msg":"合成错误"}"#.utf8), status: status, retryAfter: retry
    )))
}

@MainActor
private func makeSession(_ transport: FakeTransport, vault: MemoryVault = MemoryVault()) -> ClientSession {
    ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport), vault: vault)
}

@Suite("认证与账户隔离", .timeLimit(.minutes(1)), .isolatedUserData)
@MainActor
struct ClientSessionTests {
    @Test func profileRevisionsArePerPageAndOptional() throws {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let legacy = try decoder.decode(UserProfile.self, from: Data(Fixture.profile.utf8))
        #expect(legacy.revision(.invite) == nil && legacy.revision(.tickets) == nil)
        let json = Fixture.profile.replacingOccurrences(of: #""plan":null,"#, with: #""plan":null,"revisions":{"invite":"0a1b2c3d4e5f6071","tickets":"8192a3b4c5d6e7f8"},"#)
        let current = try decoder.decode(UserProfile.self, from: Data(json.utf8))
        #expect(current.revision(.invite) == "0a1b2c3d4e5f6071" && current.revision(.tickets) == "8192a3b4c5d6e7f8")
        #expect(current.revision(.unlock) == nil)
    }

    @Test func optionsRetryDNSOnceThenRecover() async {
        let transport = FakeTransport([
            .init(path: "/auth/options", result: .failure(.networkFailure(URLError.cannotFindHost.rawValue))),
            reply("/auth/options", Fixture.options)
        ])
        let session = makeSession(transport)
        await session.start()
        #expect(session.options?.emailVerify == true && session.message == nil && !session.busy)
        #expect(await transport.recorded().count == 2)
    }

    @Test func missingOptionsAreFetchedBeforeSendingEmailCode() async {
        let lookup = FakeTransport.Step(path: "/auth/options", result: .failure(.networkFailure(URLError.cannotFindHost.rawValue)))
        let transport = FakeTransport([lookup, lookup, lookup, reply("/auth/options", Fixture.options), reply("/auth/send-login-verify", "{}")])
        let session = makeSession(transport)
        await session.start()
        #expect(session.options == nil && !session.busy && session.phase == .signedOut)
        #expect(session.message?.contains("-1003") == true)
        #expect(await transport.recorded().count == 3)
        await session.sendEmailCode(email: "member@example.test")
        #expect(session.options?.emailVerify == true && session.emailCooldown(.login) > 0)
        #expect(await transport.recorded().count == 5)
        await session.refresh()
        #expect(await transport.recorded().count == 5)
    }

    @Test func disabledEmailLoginDoesNotSendMailOrLogin() async {
        let disabled = Fixture.options.replacingOccurrences(of: "true", with: "false")
        let transport = FakeTransport([reply("/auth/options", disabled)])
        let session = makeSession(transport)
        await session.start()
        await session.sendEmailCode(email: "member@example.test")
        await session.login(email: "member@example.test", password: "", code: "123456", emailCode: true)
        #expect(session.options?.emailVerify == false)
        #expect(session.message == "站点未开启邮箱验证码登录。")
        #expect(await transport.recorded().count == 1)
    }

    @Test func sendingEmailCodeLeavesLoginIdle() async {
        let transport = FakeTransport([reply("/auth/options", Fixture.options), reply("/auth/send-login-verify", "{}", paused: true)])
        let session = makeSession(transport)
        await session.start()
        let sending = Task { await session.sendEmailCode(email: "member@example.test") }
        await transport.waitUntilPaused()
        #expect(session.sendingEmail && !session.busy)
        await transport.resume(); await sending.value
        #expect(!session.sendingEmail && !session.busy && session.emailCooldown(.login) > 0)
    }

    // 对应 panel_api_client.dart：连接未建立时服务端必然未收到，登录也最多重来 3 轮；已发出的请求超时不重发
    @Test func loginPostRetriesOnlyUnestablishedConnections() async {
        let lookup = FakeTransport.Step(path: "/auth/login", result: .failure(.networkFailure(URLError.cannotFindHost.rawValue)))
        let transport = FakeTransport([lookup, lookup, lookup, .init(path: "/auth/login", result: .failure(.networkFailure(URLError.timedOut.rawValue)))])
        let session = makeSession(transport)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        #expect(session.phase == .signedOut && !session.busy)
        #expect(await transport.recorded().count == 3)
        await session.login(email: "member@example.test", password: "synthetic-password")
        #expect(session.phase == .signedOut && !session.busy)
        #expect(await transport.recorded().count == 4)
    }

    @Test func macUserAgentNamesSwiftImplementation() async {
        let transport = FakeTransport([reply("/auth/options", Fixture.options), reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let mac = DeviceInfo(id: "synthetic-device", name: "测试设备", model: "Mac（Apple Swift）", os: "macOS 14.0", platform: "macOS", version: "0.1.12")
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: mac, transport: transport), vault: MemoryVault())
        await session.start()
        await session.login(email: "member@example.test", password: "synthetic-password")
        let agents = await transport.recorded().compactMap { $0.value(forHTTPHeaderField: "User-Agent") }
        #expect(!agents.isEmpty && agents.allSatisfy { $0 == "ECYCloud/0.1.12 (macOS; Apple Swift)" })
    }

    @Test func loginUsesExistingContractAndRealNodePayload() async throws {
        let transport = FakeTransport([reply("/auth/options", Fixture.options), reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.start()
        await session.login(email: " MEMBER@example.test ", password: "synthetic-password")
        #expect(session.phase == .signedIn)
        #expect(!session.busy)
        #expect(session.profile?.remaining == 600)
        #expect(session.profile?.todayUsed == 250)
        #expect(session.catalog?.nodes.first?.id == "node-12")
        #expect(session.catalog?.nodes.first?.name == "测试节点")
        #expect(vault.value?.userID == 7)
        let requests = await transport.recorded()
        let login = requests[1]
        let body = try #require(JSONSerialization.jsonObject(with: login.httpBody!) as? [String: String])
        #expect(body["email"] == "member@example.test")
        #expect(body["passwd"] == "synthetic-password")
        #expect(body["device_id"] == "synthetic-device")
        #expect(login.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(login.value(forHTTPHeaderField: "User-Agent") == "ECYCloud/Pre0.1.1 (iOS)")
        #expect(login.value(forHTTPHeaderField: "X-Device-Name")?.removingPercentEncoding == "测试设备")
        #expect(requests[2].url?.host == "config.example.test")
        #expect(requests[2].value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token")
        #expect(requests[2].value(forHTTPHeaderField: "X-ECY-Node-Providers") == "1")
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "X-ECY-Connected") == nil })
    }

    @Test func twoFactorChallengeAndWrongCodeDoNotCreateSession() async {
        let transport = FakeTransport([
            failure("/auth/login", status: 401, code: 2), failure("/auth/login", status: 401),
            reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)
        ])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password", rememberPassword: true)
        #expect(session.phase == .signedOut && session.needsTwoFactor)
        #expect(vault.value == nil && vault.remembered == nil)
        await session.login(email: "member@example.test", password: "synthetic-password", code: "000000", rememberPassword: true)
        #expect(session.phase == .signedOut && session.needsTwoFactor && !session.busy && vault.remembered == nil)
        await session.login(email: "member@example.test", password: "synthetic-password", code: "123456", rememberPassword: true)
        #expect(session.phase == .signedIn && !session.needsTwoFactor)
        #expect(vault.remembered?.email == "member@example.test" && vault.remembered?.password == "synthetic-password")
    }

    @Test func rememberedPairSurvivesLogoutAndEmailCodeLoginDoesNotReplaceIt() async throws {
        let vault = MemoryVault()
        vault.remembered = RememberedLogin(email: "previous@example.test", password: "previous-password", site: Fixture.endpoints.site)
        let transport = FakeTransport([reply("/auth/options", Fixture.options), reply("/auth/login-with-verify-code", Fixture.login), reply("/config/clash", Fixture.catalog), reply("/auth/logout", "{}")])
        let session = makeSession(transport, vault: vault)
        await session.start()
        #expect(try session.loadRememberedLogin()?.email == "previous@example.test")
        await session.login(email: "member@example.test", password: "unused", code: "ABC123", emailCode: true, rememberPassword: false)
        #expect(vault.remembered?.email == "previous@example.test" && vault.remembered?.password == "previous-password")
        await session.logout()
        #expect(try session.loadRememberedLogin()?.email == "previous@example.test")
        try session.clearRememberedLogin()
        #expect(try session.loadRememberedLogin() == nil)
    }
    @Test(arguments: [false, true]) func pendingLoginCannotRestoreClearedRememberedPassword(logout: Bool) async throws {
        let vault = MemoryVault()
        let steps = [reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog, paused: true)] + (logout ? [reply("/auth/logout", "{}")] : [])
        let transport = FakeTransport(steps)
        let session = makeSession(transport, vault: vault)
        await session.restore()
        let work = Task { await session.login(email: "member@example.test", password: "synthetic-password", rememberPassword: true) }
        await transport.waitUntilPaused()
        if logout { await session.logout() } else { try session.clearRememberedLogin() }
        await transport.resume(); await work.value
        #expect(vault.remembered == nil)
    }
    @Test func rememberedLoginIsNotFilledForAnotherSite() async throws {
        let vault = MemoryVault()
        vault.remembered = RememberedLogin(email: "other@example.test", password: "synthetic-password", site: URL(string: "https://other.example.test")!)
        let session = makeSession(FakeTransport([]), vault: vault)
        await session.restore()
        #expect(try session.loadRememberedLogin() == nil)
    }

    @Test(arguments: [0, -1]) func restrictedLoginDoesNotRequestNodes(enable: Int) async {
        let login = #"{"token":"synthetic-token","expires_at":"2099-01-01T00:00:00Z","account_status":\#(Fixture.status(enable))}"#
        let transport = FakeTransport([reply("/auth/login", login)])
        let session = makeSession(transport)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        #expect(session.phase == .restricted)
        #expect(session.catalog == nil && session.profile == nil)
        #expect(await transport.recorded().count == 1)
    }

    @Test func emailLoginFetchesMissingOptionsFirstAndOmitsPassword() async throws {
        let transport = FakeTransport([
            failure("/auth/options", status: 500), reply("/auth/options", Fixture.options),
            reply("/auth/login-with-verify-code", Fixture.login), reply("/config/clash", Fixture.catalog)
        ])
        let session = makeSession(transport)
        await session.restore()
        await session.login(email: "member@example.test", password: "", code: "ABC123", emailCode: true)
        #expect(session.phase == .signedOut && session.options == nil && session.message != nil)
        #expect(await transport.recorded().count == 1)
        await session.login(email: "member@example.test", password: "unused", code: "ABC123", emailCode: true)
        let requests = await transport.recorded()
        #expect(requests[1].url?.path == "/api/client/v1/auth/options")
        let body = try #require(JSONSerialization.jsonObject(with: requests[2].httpBody!) as? [String: String])
        #expect(body["passwd"] == nil && body["code"] == "ABC123")
        #expect(session.phase == .signedIn)
    }

    @Test func offlineRestoreKeepsCredentialForRetry() async {
        let transport = FakeTransport([
            .init(path: "/user/account-status", result: .failure(.network)),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile), reply("/config/clash", Fixture.catalog)
        ])
        let vault = MemoryVault()
        vault.value = Fixture.stored
        let session = makeSession(transport, vault: vault)
        await session.restore()
        #expect(session.phase == .signedIn && vault.value != nil)
        #expect(session.profile == nil && session.catalog == nil)
        await session.refresh()
        #expect(session.phase == .signedIn && session.profile?.id == 7 && session.catalog != nil)
    }

    @Test func unauthorizedRestoreRemovesSession() async {
        let transport = FakeTransport([failure("/user/account-status", status: 401)])
        let vault = MemoryVault()
        vault.value = Fixture.stored
        let session = makeSession(transport, vault: vault)
        await session.restore()
        #expect(session.phase == .signedOut && vault.value == nil && !session.busy)
    }

    // 面板对封禁账户的非放行接口也回 401：先问账户状态，封禁就进受限页而不是退回登录页
    @Test func unauthorizedPollForBannedAccountEntersRestrictedInsteadOfSigningOut() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
                                       failure("/announcements", status: 401), reply("/user/account-status", Fixture.status(0))])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        #expect(session.phase == .signedIn)
        await #expect(throws: ClientError.self) { _ = try await session.announcements(silently: true) }
        #expect(session.phase == .restricted && session.accountStatus?.isNormal == false && vault.value != nil && session.message == nil)
    }

    @Test func unauthorizedPollSignsOutOnlyWhenTokenIsRejected() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
                                       failure("/announcements", status: 401), reply("/user/account-status", Fixture.status()),
                                       failure("/announcements", status: 401), failure("/user/account-status", status: 401)])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        _ = try? await session.announcements(silently: true)
        #expect(session.phase == .signedIn && vault.value != nil)
        _ = try? await session.announcements(silently: true)
        #expect(session.phase == .signedOut && vault.value == nil && session.message == L10n.t("登录已失效，请重新登录。"))
    }

    @Test func sessionExpiryNoticeOnlyWithinSevenDays() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let session = makeSession(transport)
        await session.restore()
        #expect(session.sessionExpiryNotice() == nil)
        await session.login(email: "member@example.test", password: "synthetic-password")
        let expiry = try #require(ISO8601DateFormatter().date(from: "2099-01-01T00:00:00Z"))
        #expect(session.sessionExpiryNotice(now: expiry.addingTimeInterval(-2 * 86_400)) == expiry)
        #expect(session.sessionExpiryNotice(now: expiry.addingTimeInterval(-7 * 86_400)) == expiry)
        #expect(session.sessionExpiryNotice(now: expiry.addingTimeInterval(-8 * 86_400)) == nil)
        #expect(session.sessionExpiryNotice() == nil)
    }

    @Test func expiredSessionNeverSendsToken() async {
        let transport = FakeTransport([])
        let vault = MemoryVault()
        vault.value = StoredSession(token: "expired", expiresAt: .distantPast, email: "member@example.test", userID: 7, endpoints: Fixture.endpoints)
        let session = makeSession(transport, vault: vault)
        await session.restore()
        #expect(vault.value == nil && session.phase == .signedOut)
        #expect(await transport.recorded().isEmpty)
    }

    @Test func lateNodesCannotRestoreDataAfterLogout() async {
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog, paused: true), reply("/auth/logout", "{}")
        ])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.restore()
        let task = Task { await session.login(email: "member@example.test", password: "synthetic-password") }
        await transport.waitUntilPaused()
        await session.logout()
        await transport.resume()
        await task.value
        #expect(session.phase == .signedOut && session.profile == nil && session.catalog == nil)
        #expect(vault.value == nil && !session.busy && !session.nodesLoading)
    }

    @Test func lateProfileCannotOverwriteNextAccount() async {
        let transport = FakeTransport([
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile, paused: true),
            reply("/auth/logout", "{}"),
            reply("/auth/login", Fixture.login.replacingOccurrences(of: "member@example.test", with: "second@example.test").replacingOccurrences(of: #""id":7"#, with: #""id":8"#)),
            reply("/config/clash", Fixture.catalog)
        ])
        let vault = MemoryVault()
        vault.value = Fixture.stored
        let session = makeSession(transport, vault: vault)
        let task = Task { await session.restore() }
        await transport.waitUntilPaused()
        await session.logout()
        await session.login(email: "second@example.test", password: "synthetic-password")
        await transport.resume()
        await task.value
        #expect(session.profile?.id == 8 && vault.value?.email == "second@example.test")
    }

    @Test func offlineLogoutClearsLocalButDoesNotClaimRemoteRevocation() async {
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            .init(path: "/auth/logout", result: .failure(.network))
        ])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        await session.logout()
        #expect(vault.value == nil && session.phase == .signedOut)
        #expect(session.message?.contains("未能确认服务器会话撤销") == true)
    }

    // 上次退出未清理完或启动时令牌已过期时并未进入已登录态，旧账户的日志与图标缓存仍要按本机会话清掉
    @Test(arguments: [true, false]) func cleanupBeforeSignInRemovesOldAccountFiles(pending: Bool) async throws {
        let vault = MemoryVault()
        vault.value = pending ? Fixture.stored : StoredSession(token: "synthetic-expired-token", expiresAt: Date(timeIntervalSince1970: 1),
                                                               email: "member@example.test", userID: 7, endpoints: Fixture.endpoints)
        vault.logoutPending = pending
        let owner = SHA256.hash(data: Data(vault.value!.token.utf8)).map { String(format: "%02x", $0) }.joined()
        let root = try #require(UserDataDirectory.override)
        let logs = try #require(ClientLogStore.directory(owner: owner))
        let icons = root.appendingPathComponent("icons/\(owner)", isDirectory: true)
        #expect(logs.path.hasPrefix(root.path))
        for directory in [logs, icons] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("synthetic".utf8).write(to: directory.appendingPathComponent("entry"))
        }
        defer { for directory in [logs, icons] { try? FileManager.default.removeItem(at: directory) } }
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: FakeTransport([])),
                                    vault: vault, connection: ConnectionController(driver: RecordingTunnelDriver()), nodeProbes: NodeProbeState(defaults: nil))
        await session.restore()
        #expect(session.phase == .signedOut && vault.value == nil)
        let deadline = ContinuousClock.now + .seconds(5)
        while FileManager.default.fileExists(atPath: logs.path), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!FileManager.default.fileExists(atPath: logs.path) && !FileManager.default.fileExists(atPath: icons.path))
    }

    // 对应 panel_origin_fallback_test.dart：只有网络层失败算不可达，HTTP 错误与鉴权失败说明主机仍在应答
    @Test func panelRequestsReportOnlyNetworkFailuresAsUnreachable() async {
        let transport = FakeTransport([.init(path: "/announcements", result: .failure(.networkFailure(URLError.timedOut.rawValue))),
                                       failure("/announcements", status: 500), failure("/announcements", status: 401, code: 0)])
        let api = PanelAPI(device: Fixture.device, transport: transport)
        var events: [Bool] = []
        api.route.reached = { _, reachable in events.append(reachable) }
        for _ in 0..<3 { _ = try? await api.perform("/announcements", origin: Fixture.endpoints.site, token: "synthetic-token") }
        #expect(events == [false, true, true])
    }

    @Test func unreachablePersistedOriginFallsBackToBundledAndPersistsAfterRecovery() async throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var instant = base
        let vault = MemoryVault()
        let moved = try PanelEndpoints(site: "https://moved.example.test", config: "https://moved-config.example.test")
        vault.endpoints = moved
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: FakeTransport([])),
                                    vault: vault, now: { instant })
        let probe = moved.site.appendingPathComponent("api/client/v1/auth/options")
        for minutes in [0.0, 9] { instant = base.addingTimeInterval(minutes * 60); session.api.route.reach(probe, false) }
        session.api.route.reach(probe, true)
        for minutes in [9.0, 18, 18] { instant = base.addingTimeInterval(minutes * 60); session.api.route.reach(probe, false) }
        #expect(session.endpoints == moved)
        instant = base.addingTimeInterval(20 * 60)
        session.api.route.reach(probe, false)
        #expect(session.endpoints.site == Fixture.endpoints.site && session.endpoints.config == moved.config)
        #expect(vault.endpoints == moved)
        session.api.route.reach(Fixture.endpoints.site.appendingPathComponent("api/client/v1/auth/options"), true)
        #expect(vault.endpoints?.site == Fixture.endpoints.site && vault.endpoints?.config == moved.config)
    }

    @Test func unreachableBundledOriginSwitchesBackInsteadOfSticking() async throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var instant = base
        let vault = MemoryVault()
        let moved = try PanelEndpoints(site: "https://moved.example.test", config: "https://moved-config.example.test")
        vault.endpoints = moved
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: FakeTransport([])),
                                    vault: vault, now: { instant })
        for minutes in [0.0, 5, 10] { instant = base.addingTimeInterval(minutes * 60); session.api.route.reach(moved.config, false) }
        #expect(session.endpoints.config == Fixture.endpoints.config && session.endpoints.site == moved.site)
        for minutes in [10.0, 15, 20] { instant = base.addingTimeInterval(minutes * 60); session.api.route.reach(Fixture.endpoints.config, false) }
        #expect(session.endpoints == moved && vault.endpoints == moved)
    }

    @Test func keychainDeletionFailureCannotRestoreOldLogin() async {
        let vault = MemoryVault()
        vault.value = Fixture.stored
        vault.logoutPending = true
        vault.failClear = true
        let transport = FakeTransport([])
        let session = makeSession(transport, vault: vault)
        await session.restore()
        #expect(session.phase == .cleanupFailed && vault.logoutPending)
        await session.login(email: "member@example.test", password: "synthetic-password")
        #expect(await transport.recorded().isEmpty)
        vault.failClear = false
        await session.logout()
        #expect(session.phase == .signedOut && vault.value == nil && !vault.logoutPending)
    }

    @Test func keychainSaveFailureKeepsLoginForThisRunWithoutRevokingIt() async {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let vault = MemoryVault()
        vault.failSave = true
        let session = makeSession(transport, vault: vault)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        #expect(session.phase == .signedIn && vault.value == nil && session.profile?.id == 7 && session.catalog != nil)
        #expect(await !transport.recorded().contains { $0.url?.path.hasSuffix("/auth/logout") == true })
    }

    @Test func keychainReadFailureOnLaunchShowsErrorAndCanBeRetried() async {
        let transport = FakeTransport([reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile), reply("/config/clash", Fixture.catalog)])
        let vault = MemoryVault()
        vault.value = Fixture.stored
        vault.failLoad = true
        let session = makeSession(transport, vault: vault)
        await session.start()
        #expect(session.phase == .starting && !session.busy && !session.panelOffline)
        #expect(session.message == ClientError.keychain(-1).localizedDescription)
        #expect(await transport.recorded().isEmpty)
        vault.failLoad = false
        await session.start()
        #expect(session.phase == .signedIn && session.message == nil && session.profile?.id == 7 && session.catalog != nil)
    }

    @Test func accountOptionsAreKeptForAccountPage() async {
        let transport = FakeTransport([reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile), reply("/config/clash", Fixture.catalog), reply("/auth/options", Fixture.options)])
        let vault = MemoryVault()
        vault.value = Fixture.stored
        let session = makeSession(transport, vault: vault)
        await session.start()
        #expect(session.phase == .signedIn && session.options == nil)
        _ = try? await session.accountOptions()
        #expect(session.options?.enableKill == true)
        #expect(session.options?.passwordChangeNotice == "修改密码后需重新登录")
    }

    @Test func passwordChangeNoticeNamesTelegramProxyOnlyWhenEnabled() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        func notice(_ reset: Bool, _ mtproxy: String) throws -> String {
            let json = Fixture.options.replacingOccurrences(of: #""enable_password_change_reset_subscription":false"#, with: #""enable_password_change_reset_subscription":\#(reset)\#(mtproxy)"#)
            return try decoder.decode(AuthOptions.self, from: Data(json.utf8)).passwordChangeNotice
        }
        #expect(try notice(true, "") == "修改密码后将重置订阅链接与节点密码，并需重新登录")
        #expect(try notice(true, #","mtproxy_enabled":false"#) == "修改密码后将重置订阅链接与节点密码，并需重新登录")
        #expect(try notice(true, #","mtproxy_enabled":true"#) == "修改密码后将重置订阅链接、节点密码与 Telegram 代理链接，并需重新登录")
        #expect(try notice(false, #","mtproxy_enabled":true"#) == "修改密码后需重新登录")
    }

    @Test func profileRefreshWritesKeychainOnlyOnChangeAndWriteFailureIsNotPanelOutage() async {
        let transport = FakeTransport([
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile), reply("/config/clash", Fixture.catalog),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile)
        ])
        let vault = MemoryVault()
        vault.value = StoredSession(token: "synthetic-token", expiresAt: Fixture.stored.expiresAt, email: "member@example.test", userID: nil, endpoints: Fixture.endpoints)
        vault.failSave = true
        let session = makeSession(transport, vault: vault)
        await session.restore()
        #expect(vault.saveAttempts == 1 && session.message == ClientError.keychain(-1).localizedDescription)
        #expect(session.phase == .signedIn && !session.panelOffline && session.profile?.id == 7 && session.catalog != nil)
        await session.refresh()
        #expect(vault.saveAttempts == 1 && session.message == nil && !session.panelOffline && session.phase == .signedIn)
    }

    @Test func invalidDeliveredOriginsAreIgnoredAndValidOnesStillOffered() async {
        let user = Fixture.profile.replacingOccurrences(of: #""api_origin":"https://config.example.test""#, with: #""api_origin":"""#)
            .replacingOccurrences(of: "https://site.example.test", with: "http://plain.example.test")
        let options = Fixture.options.replacingOccurrences(of: "https://site.example.test", with: "javascript:alert(1)")
            .replacingOccurrences(of: "config.example.test", with: "next-config.example.test")
        let transport = FakeTransport([
            reply("/auth/login", #"{"token":"synthetic-token","expires_at":"2099-01-01T00:00:00+00:00","user":\#(user)}"#),
            reply("/config/clash", Fixture.catalog),
            reply("/auth/logout", "{}"),
            reply("/auth/options", options), probe("next-config.example.test", "/config/revision", reachable: true)
        ])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        #expect(session.phase == .signedIn && session.endpoints == Fixture.endpoints && vault.value?.endpoints == Fixture.endpoints)
        await session.logout()
        await session.loadOptions()
        await session.originProbe?.value
        #expect(session.options != nil && session.endpoints.site == Fixture.endpoints.site && session.endpoints.config.host == "next-config.example.test")
    }

    @Test func malformedNodeRefreshPreservesPreviousCatalog() async {
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/config/clash", #"{"revision":"bad","config":{"proxies":"wrong"},"node_labels":[]}"#)
        ])
        let session = makeSession(transport)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        await session.loadNodes()
        #expect(session.catalog?.revision == "revision-1" && session.nodesError != nil)
        #expect(!session.nodesLoading && session.phase == .signedIn)
    }

    // 对应 connection_controller.dart 的 _acceptRemote：结构检查不通过时保留上一份目录与缓存，弹窗列出问题，同一组问题只弹一次
    @Test func invalidNodeRefreshKeepsCatalogAndCacheAndAlertsOnce() async throws {
        let invalid = Fixture.catalog.replacingOccurrences(of: "revision-1", with: "revision-2")
            .replacingOccurrences(of: #""rules":["MATCH,主节点"]"#, with: #""rules":["MATCH,主节点"],"geox-url":{"mmdb":"http://example.test/geoip.metadb"}"#)
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/config/clash", invalid), reply("/config/clash", invalid)
        ])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ecycloud-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PanelResponseCache(directory: directory)
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport), vault: MemoryVault(), cache: cache)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        #expect(session.catalog?.revision == "revision-1" && session.configAlert == nil)
        await session.loadNodes()
        let issue = L10n.t("geox-url「{0}」必须使用 https", ["mmdb"])
        #expect(session.catalog?.revision == "revision-1" && session.configAlert == issue && session.nodesError?.contains(issue) == true)
        let binding = session.api.cacheBinding(Fixture.endpoints, token: "synthetic-token")
        cache.saveProfile(Fixture.response(Fixture.profile).data, account: "member@example.test")
        #expect(cache.restore(account: "member@example.test", binding: binding, sealKey: session.api.cacheKey(token: "synthetic-token"),
                              now: Date())?.catalog?.revision == "revision-1")
        session.configAlert = nil
        await session.loadNodes()
        #expect(session.configAlert == nil && session.catalog?.revision == "revision-1")
        #expect(await transport.recorded().count == 4)
    }

    @Test func rateLimitPreventsImmediateResubmission() async {
        let transport = FakeTransport([failure("/auth/login", status: 429, retry: 30)])
        let session = makeSession(transport)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        await session.login(email: "member@example.test", password: "synthetic-password")
        #expect(await transport.recorded().count == 1)
        #expect(!session.busy && session.phase == .signedOut)
    }

    @Test func changedAccountIdentityIsRejectedOnRestore() async {
        let transport = FakeTransport([
            reply("/user/account-status", Fixture.status()),
            reply("/user/profile", Fixture.profile.replacingOccurrences(of: #""id":7"#, with: #""id":999"#))
        ])
        let vault = MemoryVault()
        vault.value = Fixture.stored
        let session = makeSession(transport, vault: vault)
        await session.restore()
        #expect(session.phase == .signedIn && session.profile == nil && session.catalog == nil)
    }

    @Test func refreshFetchesNodesOnlyWhenRevisionChanges() async {
        let next = Fixture.catalog.replacingOccurrences(of: "revision-1", with: "revision-2")
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile.replacingOccurrences(of: "revision-1", with: "revision-2")),
            reply("/config/clash", next)
        ])
        let session = makeSession(transport)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        await session.refresh()
        #expect(session.catalog?.revision == "revision-1")
        #expect(await transport.recorded().filter { $0.url?.path.hasSuffix("/config/clash") == true }.count == 1)
        await session.refresh()
        #expect(session.catalog?.revision == "revision-2")
        #expect(await transport.recorded().count == 7)
    }

    // 对应 connection_controller.dart 的 _remoteUpdateDue：revision 不变也按 profile-update-interval 定时重拉，内容相同不重连
    @Test func refreshRefetchesUnchangedRevisionOnceUpdateIntervalElapses() async throws {
        final class Clock { var value: Date; init(_ value: Date) { self.value = value } }
        let issued = 1_800_000_000
        let clock = Clock(Date(timeIntervalSince1970: TimeInterval(issued + 60)))
        func clash(_ issuedAt: Int) -> FakeTransport.Step {
            let json = Fixture.catalog.replacingOccurrences(of: "\(Fixture.fetchedAt)", with: "\(issuedAt)")
            return .init(path: "/config/clash", result: .success(HTTPResult(data: Data(#"{"ret":1,"data":\#(json)}"#.utf8), status: 200, profileUpdateInterval: "2")))
        }
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), clash(issued),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile), clash(issued + 7200),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile)
        ])
        let driver = RecordingTunnelDriver()
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                    vault: MemoryVault(), connection: ConnectionController(driver: driver), nodeProbes: NodeProbeState(defaults: nil),
                                    now: { clock.value })
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        #expect(session.catalog?.updateIntervalHours == 2)
        await session.connect()
        driver.statusChanged?(.connected)
        #expect(driver.starts.count == 1 && session.connection?.state == .connected)
        func clashCount() async -> Int { await transport.recorded().filter { $0.url?.path.hasSuffix("/config/clash") == true }.count }
        clock.value = Date(timeIntervalSince1970: TimeInterval(issued + 7199))
        await session.refresh()
        #expect(await clashCount() == 1)
        clock.value = Date(timeIntervalSince1970: TimeInterval(issued + 7200))
        await session.refresh()
        let due = await clashCount()
        #expect(due == 2 && session.catalog?.revision == "revision-1")
        #expect(driver.starts.count == 1 && driver.stopCount == 0 && session.connection?.state == .connected)
        await session.refresh()
        let after = await clashCount()
        let total = await transport.recorded().count
        #expect(after == 2 && total == 11)
        session.connection?.disconnect()
    }

    @Test func invalidOrMissingUpdateIntervalFallsBackToDefault() throws {
        for raw in [nil, "", "0", "-1", "8761", "abc", "1.5", "24h"] { #expect(NodeCatalog.updateIntervalHours(raw) == nil) }
        #expect(NodeCatalog.updateIntervalHours("1") == 1 && NodeCatalog.updateIntervalHours(" 12 ") == 12 && NodeCatalog.updateIntervalHours("8760") == 8760)
        var catalog = try NodeCatalog(JSONSerialization.jsonObject(with: Data(Fixture.catalog.utf8)) as! [String: Any])
        let issued = Date(timeIntervalSince1970: TimeInterval(Fixture.fetchedAt))
        catalog.updateIntervalHours = NodeCatalog.updateIntervalHours("0")
        #expect(!catalog.updateDue(at: issued.addingTimeInterval(24 * 3600 - 1)) && catalog.updateDue(at: issued.addingTimeInterval(24 * 3600)))
        catalog.updateIntervalHours = 2
        #expect(catalog.updateDue(at: issued.addingTimeInterval(2 * 3600)))
        let legacy = try NodeCatalog(["revision": "r", "config": ["proxies": [Any]()], "node_labels": [String: String]()])
        #expect(legacy.updateDue(at: issued))
    }

    @Test func updateIntervalPersistsWithCachedConfig() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ecycloud-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PanelResponseCache(directory: directory)
        cache.saveProfile(Fixture.response(Fixture.profile).data, account: "member@example.test")
        let key = SymmetricKey(size: .bits256)
        cache.saveConfig(Fixture.response(Fixture.catalog).data, account: "member@example.test", binding: "binding", sealKey: key, updateIntervalHours: 6)
        let restored = try #require(cache.restore(account: "member@example.test", binding: "binding", sealKey: key, now: Date())?.catalog)
        #expect(restored.updateIntervalHours == 6 && restored.issuedAt == Date(timeIntervalSince1970: TimeInterval(Fixture.fetchedAt)))
        cache.saveConfig(Fixture.response(Fixture.catalog).data, account: "member@example.test", binding: "binding", sealKey: key, updateIntervalHours: 9000)
        #expect(cache.restore(account: "member@example.test", binding: "binding", sealKey: key, now: Date())?.catalog?.updateIntervalHours == nil)
    }

    @Test func refreshRestrictionClearsPreviouslyLoadedNodes() async {
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/account-status", Fixture.status(0))
        ])
        let session = makeSession(transport)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        await session.refresh()
        #expect(session.phase == .restricted && session.catalog == nil && session.profile == nil)
    }

    // 新地址先探测可达再采用：采用后的请求打新地址并落盘，登录响应里的地址同样先探再切
    @Test func advertisedOriginsApplyToFollowingRequestsAndPersist() async {
        let options = Fixture.options.replacingOccurrences(of: "site.example.test", with: "next-site.example.test")
        let transport = FakeTransport([
            reply("/auth/options", options), probe("next-site.example.test", "/auth/options", reachable: true),
            reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            probe("site.example.test", "/auth/options", reachable: true)
        ])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.start()
        await session.originProbe?.value
        #expect(vault.endpoints?.site.host == "next-site.example.test")
        await session.login(email: "member@example.test", password: "synthetic-password")
        await session.originProbe?.value
        let requests = await transport.recorded()
        #expect(requests.first { $0.url?.path == "/api/client/v1/auth/login" }?.url?.host == "next-site.example.test")
        #expect(vault.value?.endpoints == Fixture.endpoints)
    }

    // 回退到出包地址后面板仍下发那个连不上的旧地址：探测失败就留在出包地址，10 分钟内不再探；探测不带令牌、不计入回退计数
    @Test func deliveredUnreachableOriginIsProbedInsteadOfSwitchingBack() async throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var instant = base
        let vault = MemoryVault()
        let moved = try PanelEndpoints(site: "https://moved.example.test", config: "https://moved-config.example.test")
        vault.endpoints = moved
        let options = Fixture.options.replacingOccurrences(of: "https://site.example.test", with: moved.site.absoluteString)
            .replacingOccurrences(of: "https://config.example.test", with: moved.config.absoluteString)
        let transport = FakeTransport([
            reply("/auth/options", options), probe("moved.example.test", "/auth/options", reachable: false),
            reply("/auth/options", options),
            reply("/auth/options", options), probe("moved.example.test", "/auth/options", reachable: false)
        ])
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                    vault: vault, now: { instant })
        await session.restore()
        let movedProbe = moved.site.appendingPathComponent("api/client/v1/auth/options")
        for minutes in [0.0, 5, 10] { instant = base.addingTimeInterval(minutes * 60); session.api.route.reach(movedProbe, false) }
        session.api.route.reach(Fixture.endpoints.site.appendingPathComponent("api/client/v1/auth/options"), true)
        #expect(session.endpoints.site == Fixture.endpoints.site && vault.endpoints?.site == Fixture.endpoints.site)
        await session.loadOptions()
        await session.originProbe?.value
        #expect(session.endpoints.site == Fixture.endpoints.site && vault.endpoints?.site == Fixture.endpoints.site)
        instant = base.addingTimeInterval(19 * 60)
        await session.loadOptions()
        await session.originProbe?.value
        instant = base.addingTimeInterval(20 * 60)
        await session.loadOptions()
        await session.originProbe?.value
        #expect(session.endpoints.site == Fixture.endpoints.site && vault.endpoints?.site == Fixture.endpoints.site)
        let probes = await transport.recorded().filter { $0.url?.host == "moved.example.test" }
        #expect(probes.count == 2 && probes.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
    }

    // 配置域没有公开接口：不带令牌探 /config/revision，鉴权中间件回 401 也算可达，立即采用并落盘；站点地址不受影响
    @Test func reachableDeliveredConfigOriginIsAdoptedAfterProbe() async throws {
        let options = Fixture.options.replacingOccurrences(of: "config.example.test", with: "next-config.example.test")
        let transport = FakeTransport([reply("/auth/options", options), probe("next-config.example.test", "/config/revision", reachable: true)])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.restore()
        await session.loadOptions()
        await session.originProbe?.value
        #expect(session.endpoints.config.host == "next-config.example.test" && session.endpoints.site == Fixture.endpoints.site)
        #expect(vault.endpoints?.config.host == "next-config.example.test")
        let probe = try #require(await transport.recorded().last)
        #expect(probe.url?.path == "/api/client/v1/config/revision" && probe.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test(arguments: [
        #"{"token":"","expires_at":"2099-01-01T00:00:00Z","user":\#(Fixture.profile)}"#,
        #"{"token":"synthetic-token","expires_at":"not-a-date","user":\#(Fixture.profile)}"#,
        #"{"token":"synthetic-token","expires_at":"2099-01-01T00:00:00Z"}"#,
        #"{"token":"synthetic-token","expires_at":"2000-01-01T00:00:00Z","user":\#(Fixture.profile)}"#
    ]) func malformedLoginCannotCreateSession(payload: String) async {
        let transport = FakeTransport([reply("/auth/login", payload)])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        #expect(session.phase == .signedOut && !session.busy && vault.value == nil)
    }
}

@Suite("响应结构与地址边界")
struct ParsingTests {
    @Test func keychainErrorsIdentifyPermissionFailureWithoutAssumingLockedDevice() {
        let missingPermission = ClientError.keychain(errSecMissingEntitlement).localizedDescription
        #expect(missingPermission.contains("缺少钥匙串访问权限"))
        #expect(missingPermission.contains(String(errSecMissingEntitlement)))
        #expect(!missingPermission.contains("解锁"))
        let unknown = ClientError.keychain(-1).localizedDescription
        #expect(unknown.contains("-1") && !unknown.contains("解锁"))
        #expect(ClientError.keychain(errSecInteractionNotAllowed).localizedDescription.contains("确认设备已解锁"))
    }

    private func decode(_ json: String) throws -> NodeCatalog {
        try NodeCatalog(JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any])
    }

    @Test func supportsLegacyNodesAndEmptyPHPMaps() throws {
        let legacy = try decode(#"{"revision":"old","config":{"proxies":[{"name":"node-1","type":"trojan"}]},"node_labels":[]}"#)
        #expect(legacy.nodes.first?.name == "node-1")
        let empty = try decode(#"{"revision":"empty","config":{"proxies":[]},"node_labels":[]}"#)
        #expect(empty.nodes.isEmpty)
    }

    @Test(arguments: [
        #"{"revision":"bad","config":{"proxies":[]},"node_labels":["bad"]}"#,
        #"{"revision":"bad","config":{"proxies":[{"name":"a","type":"ss"},{"name":"a","type":"ss"}]},"node_labels":{}}"#,
        #"{"revision":"bad","config":{"proxies":[{"name":"a"}]},"node_labels":{}}"#
    ]) func rejectsInvalidNodeData(json: String) {
        #expect(throws: (any Error).self) { try decode(json) }
    }

    @Test(arguments: ["http://example.test", "file:///tmp/test", "https://user:pass@example.test", "https://", "https://example.test:99999"])
    func rejectsUnsafeOrigins(origin: String) {
        #expect(throws: ClientError.configuration) { try PanelEndpoints(site: origin, config: "https://example.test") }
    }

    @Test func originsStripPathsAndQueries() throws {
        let result = try PanelEndpoints(site: "https://example.test/nested?token=bad#anchor", config: "https://config.example.test:8443/a")
        #expect(result.site.absoluteString == "https://example.test")
        #expect(result.config.absoluteString == "https://config.example.test:8443")
    }
}

private final class MemoryKeychain: @unchecked Sendable {
    private var items: [String: [String: Any]] = [:]

    func item(_ service: String, _ account: String) -> [String: Any]? { items["\(service)/\(account)"] }
    func corrupt(_ service: String, _ account: String) { items["\(service)/\(account)"]?[kSecValueData as String] = Data("not json".utf8) }

    private func key(_ query: CFDictionary) -> String {
        let query = query as NSDictionary
        return "\(query[kSecAttrService as String] ?? "")/\(query[kSecAttrAccount as String] ?? "")"
    }

    var calls: KeychainVault.Keychain {
        KeychainVault.Keychain(
            copy: { query, result in
                guard let data = self.items[self.key(query)]?[kSecValueData as String] as? Data else { return errSecItemNotFound }
                result?.pointee = data as NSData
                return errSecSuccess
            },
            add: { attributes, _ in
                let key = self.key(attributes)
                guard self.items[key] == nil else { return errSecDuplicateItem }
                self.items[key] = attributes as NSDictionary as? [String: Any]
                return errSecSuccess
            },
            update: { query, changes in
                let key = self.key(query)
                guard let item = self.items[key], let changes = changes as NSDictionary as? [String: Any] else { return errSecItemNotFound }
                self.items[key] = item.merging(changes) { _, new in new }
                return errSecSuccess
            },
            delete: { query in self.items.removeValue(forKey: self.key(query)) == nil ? errSecItemNotFound : errSecSuccess }
        )
    }
}

@Suite("面板地址与钥匙串", .timeLimit(.minutes(1)), .isolatedUserData)
@MainActor
struct KeychainOriginTests {
    @Test func corruptedStoredSessionIsDiscardedInsteadOfBlockingLaunch() async throws {
        let suite = "ECYCloudTests.vault.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!; defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MemoryKeychain(), service = "ECYCloudTests.corrupt.\(UUID())"
        let vault = KeychainVault(service: service, defaults: defaults, keychain: keychain.calls)
        try vault.save(Fixture.stored)
        keychain.corrupt(service, "session")
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: FakeTransport([reply("/auth/options", Fixture.options)])), vault: vault)
        await session.start()
        #expect(session.phase == .signedOut && keychain.item(service, "session") == nil && session.options != nil)
    }

    @Test func tamperedLegacyPreferenceCannotRedirectPanelRequests() async throws {
        let suite = "ECYCloudTests.vault.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!; defer { defaults.removePersistentDomain(forName: suite) }
        let forged = try JSONEncoder().encode(PanelEndpoints(site: "https://attacker.example.test", config: "https://attacker-config.example.test"))
        defaults.set(forged, forKey: "\(suite).origins")
        let vault = KeychainVault(service: suite, defaults: defaults, keychain: MemoryKeychain().calls)
        #expect(defaults.object(forKey: "\(suite).origins") == nil)
        defaults.set(forged, forKey: "\(suite).origins")
        let transport = FakeTransport([reply("/auth/options", Fixture.options)])
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport), vault: vault)
        #expect(session.endpoints == Fixture.endpoints)
        await session.start()
        #expect(await transport.recorded().map(\.url?.host) == ["site.example.test"])
        #expect(vault.endpoints == Fixture.endpoints)
    }

    @Test func savedOriginsReadBackFromKeychainWithCredentialProtection() throws {
        let suite = "ECYCloudTests.vault.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!; defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MemoryKeychain()
        let vault = KeychainVault(service: suite, defaults: defaults, keychain: keychain.calls)
        let next = try PanelEndpoints(site: "https://next-site.example.test", config: "https://next-config.example.test")
        vault.endpoints = next
        #expect(defaults.object(forKey: "\(suite).origins") == nil)
        try vault.save(Fixture.stored)
        #expect(KeychainVault(service: suite, defaults: defaults, keychain: keychain.calls).endpoints == next)
        #expect(KeychainVault(service: suite + ".other", defaults: defaults, keychain: keychain.calls).endpoints == nil)
        for account in ["origins", "session"] {
            let item = try #require(keychain.item(suite, account))
            #expect(item[kSecClass as String] as? String == kSecClassGenericPassword as String)
            #expect(item[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(item[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(item[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        }
    }

    @Test func logoutClearsSessionButKeepsOriginsLikeRememberedLogin() async throws {
        let suite = "ECYCloudTests.vault.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!; defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MemoryKeychain()
        let bundled = try PanelEndpoints(site: "https://bundled.example.test", config: "https://bundled-config.example.test")
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog), reply("/auth/logout", "{}"),
                                       probe("site.example.test", "/auth/options", reachable: true),
                                       probe("config.example.test", "/config/revision", reachable: true)])
        let vault = KeychainVault(service: suite, defaults: defaults, keychain: keychain.calls)
        let session = ClientSession(endpoints: bundled, api: PanelAPI(device: Fixture.device, transport: transport), vault: vault)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password", rememberPassword: true)
        await session.originProbe?.value
        #expect(session.phase == .signedIn && keychain.item(suite, "session") != nil)
        await session.logout()
        #expect(session.phase == .signedOut && !vault.logoutPending)
        #expect(keychain.item(suite, "session") == nil && keychain.item(suite, "remembered-login") != nil)
        #expect(vault.endpoints == Fixture.endpoints)
        let relaunched = ClientSession(endpoints: bundled, api: PanelAPI(device: Fixture.device, transport: transport),
                                       vault: KeychainVault(service: suite, defaults: defaults, keychain: keychain.calls))
        #expect(relaunched.endpoints == Fixture.endpoints)
        vault.endpoints = nil
        #expect(keychain.item(suite, "origins") == nil && vault.endpoints == nil)
    }
}


@Suite("注册、恢复与公共文档", .timeLimit(.minutes(1)), .isolatedUserData)
@MainActor
struct AuthWorkflowTests {
    @Test func registrationUsesExistingContractAndStoresSession() async throws {
        let transport = FakeTransport([reply("/auth/options", Fixture.options), reply("/auth/register", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.start()
        await session.register(name: " 测试账户 ", email: " MEMBER@example.test ", password: "synthetic-password", confirmation: "synthetic-password", invite: " invitation ", emailCode: "123456", agreed: true)
        #expect(session.phase == .signedIn && vault.value?.userID == 7)
        let requests = await transport.recorded()
        let body = try #require(JSONSerialization.jsonObject(with: requests[1].httpBody!) as? [String: String])
        #expect(body["name"] == "测试账户" && body["email"] == "member@example.test")
        #expect(body["passwd"] == body["repasswd"] && body["code"] == "invitation")
        #expect(body["emailcode"] == "123456" && body["device_id"] == "synthetic-device")
        #expect(requests[1].url?.host == "site.example.test")
    }

    @Test(arguments: ["close", "invite"])
    func closedRegistrationAndMissingInvitationDoNotSubmit(mode: String) async {
        let options = Fixture.options.replacingOccurrences(of: "open", with: mode)
        let transport = FakeTransport([reply("/auth/options", options)])
        let session = makeSession(transport)
        await session.start()
        await session.register(name: "测试", email: "member@example.test", password: "synthetic-password", confirmation: "synthetic-password", invite: "", emailCode: "123456", agreed: true)
        #expect(session.phase == .signedOut && session.message != nil)
        #expect(await transport.recorded().count == 1)
    }

    @Test func registrationRequiresAgreementAndVerification() async {
        let transport = FakeTransport([reply("/auth/options", Fixture.options)])
        let session = makeSession(transport)
        await session.start()
        await session.register(name: "测试", email: "member@example.test", password: "synthetic-password", confirmation: "synthetic-password", invite: "", emailCode: "123456", agreed: false)
        #expect(session.message == "请先同意服务条款与隐私政策")
        await session.register(name: "测试", email: "member@example.test", password: "synthetic-password", confirmation: "synthetic-password", invite: "", emailCode: "", agreed: true)
        #expect(session.message == "请填写邮箱验证码。")
        #expect(await transport.recorded().count == 1)
    }

    @Test func failedCredentialSaveKeepsNewRegistrationForThisRun() async {
        let transport = FakeTransport([reply("/auth/options", Fixture.options), reply("/auth/register", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let vault = MemoryVault()
        vault.failSave = true
        let session = makeSession(transport, vault: vault)
        await session.start()
        await session.register(name: "测试", email: "member@example.test", password: "synthetic-password", confirmation: "synthetic-password", invite: "", emailCode: "123456", agreed: true)
        #expect(session.phase == .signedIn && vault.value == nil && session.profile?.id == 7)
        #expect(await !transport.recorded().contains { $0.url?.path.hasSuffix("/auth/logout") == true })
    }

    @Test func resetAcceptsEmailLinkAndUsesPasswordField() async throws {
        let response = HTTPResult(data: Data(#"{"ret":1,"msg":"密码已重置","data":\#(Fixture.login)}"#.utf8), status: 200)
        let transport = FakeTransport([.init(path: "/auth/password-reset/confirm", result: .success(response)), reply("/config/clash", Fixture.catalog)])
        let session = makeSession(transport)
        await session.restore()
        await session.resetPassword(tokenInput: "https://site.example.test/password/token/synthetic-reset", password: "synthetic-password", confirmation: "synthetic-password")
        #expect(session.phase == .signedIn && session.message == "密码已重置")
        let requests = await transport.recorded()
        let body = try #require(JSONSerialization.jsonObject(with: requests[0].httpBody!) as? [String: String])
        #expect(body["token"] == "synthetic-reset" && body["password"] == "synthetic-password")
        #expect(body["passwd"] == nil && body["repasswd"] == body["password"])
    }

    @Test func passwordChangedWithoutTokenShowsSuccessAndStaysSignedOut() async {
        let reply = HTTPResult(data: Data(#"{"ret":0,"msg":"修改成功，请使用新密码重新登录","password_changed":true}"#.utf8), status: 200)
        let transport = FakeTransport([.init(path: "/auth/password-reset/confirm", result: .success(reply))])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.restore()
        await session.resetPassword(tokenInput: "synthetic-reset", password: "synthetic-password", confirmation: "synthetic-password")
        #expect(session.passwordResetNotice == L10n.message("修改成功，请使用新密码重新登录"))
        #expect(session.message == nil && !session.needsTwoFactor)
        #expect(session.phase == .signedOut && session.profile == nil && vault.value == nil)
        #expect(await transport.recorded().count == 1)
        session.dismissPasswordResetNotice()
        #expect(session.passwordResetNotice == nil && session.phase == .signedOut)
    }

    @Test(arguments: [#"{"ret":0,"msg":"合成错误"}"#, #"{"ret":0,"msg":"合成错误","password_changed":false}"#])
    func otherResetFailuresStayFailures(body: String) async {
        let reply = HTTPResult(data: Data(body.utf8), status: 200)
        let transport = FakeTransport([.init(path: "/auth/password-reset/confirm", result: .success(reply))])
        let session = makeSession(transport)
        await session.restore()
        await session.resetPassword(tokenInput: "synthetic-reset", password: "synthetic-password", confirmation: "synthetic-password")
        #expect(session.passwordResetNotice == nil && session.message == L10n.message("合成错误") && session.phase == .signedOut)
    }

    @Test func passwordChangedOnErrorStatusOrOtherEntryIsNotSuccess() async {
        let denied = HTTPResult(data: Data(#"{"ret":0,"msg":"合成错误","password_changed":true}"#.utf8), status: 403)
        let session = makeSession(FakeTransport([.init(path: "/auth/password-reset/confirm", result: .success(denied))]))
        await session.restore()
        await session.resetPassword(tokenInput: "synthetic-reset", password: "synthetic-password", confirmation: "synthetic-password")
        #expect(session.passwordResetNotice == nil && session.message == L10n.message("合成错误"))
        let register = HTTPResult(data: Data(#"{"ret":0,"msg":"合成错误","password_changed":true}"#.utf8), status: 200)
        let other = makeSession(FakeTransport([.init(path: "/auth/register", result: .success(register))]))
        await other.restore()
        await other.register(name: "member", email: "member@example.test", password: "synthetic-password", confirmation: "synthetic-password", invite: "", emailCode: "", agreed: true)
        #expect(other.passwordResetNotice == nil && other.phase == .signedOut)
    }

    @Test func resetReplyAfterLogoutCannotRestoreAccount() async {
        let transport = FakeTransport([reply("/auth/password-reset/confirm", Fixture.login, paused: true)])
        let vault = MemoryVault()
        let session = makeSession(transport, vault: vault)
        await session.restore()
        let request = Task { await session.resetPassword(tokenInput: "synthetic-reset", password: "synthetic-password", confirmation: "synthetic-password") }
        await transport.waitUntilPaused()
        await session.logout()
        await transport.resume()
        await request.value
        #expect(session.phase == .signedOut && session.profile == nil && vault.value == nil)
    }

    @Test func emailCooldownIsPerPurposeAndFailureDoesNotStartIt() async {
        var instant = Date(timeIntervalSince1970: 1_800_000_000)
        let transport = FakeTransport([
            reply("/auth/options", Fixture.options), reply("/auth/send-register-verify", "{}"),
            failure("/auth/password-reset", status: 503), reply("/auth/password-reset", "{}"), reply("/auth/send-register-verify", "{}")
        ])
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport), vault: MemoryVault(), now: { instant })
        await session.start()
        #expect(await session.sendEmail(email: "member@example.test", purpose: .registration))
        #expect(session.emailCooldown(.registration) == 60)
        #expect(!(await session.sendEmail(email: "member@example.test", purpose: .registration)))
        #expect(!(await session.sendEmail(email: "member@example.test", purpose: .passwordReset)))
        #expect(session.emailCooldown(.passwordReset) == 0)
        #expect(await session.sendEmail(email: "member@example.test", purpose: .passwordReset))
        instant += 61
        #expect(await session.sendEmail(email: "member@example.test", purpose: .registration))
        #expect(await transport.recorded().count == 5)
    }

    @Test func sensitiveResetValuesAreRemovedFromServerMessages() async {
        let reply = HTTPResult(data: Data(#"{"ret":0,"msg":"synthetic-reset synthetic-password"}"#.utf8), status: 400)
        let transport = FakeTransport([.init(path: "/auth/password-reset/confirm", result: .success(reply))])
        let session = makeSession(transport)
        await session.restore()
        await session.resetPassword(tokenInput: "synthetic-reset", password: "synthetic-password", confirmation: "synthetic-password")
        #expect(session.message?.contains("synthetic-") == false && session.phase == .signedOut)
    }
}

@Suite("文档与恢复令牌解析")
struct AuthParsingTests {
    @Test(arguments: ["", "javascript:alert(1)/bad", "https://example.test/not-reset/token", "https://user:pass@example.test/password/token/test", "https://example.test/password/token/a/b", "token with spaces", "file:///password/token/test", "https://example.test/password/token/a%2Fb"])
    func invalidResetInputsAreRejected(input: String) {
        #expect(PasswordResetToken.fromInput(input) == nil)
    }

    @Test func acceptsRawAndLinkedResetTokens() {
        #expect(PasswordResetToken.fromInput("  synthetic-token  ") == "synthetic-token")
        #expect(PasswordResetToken.fromInput("https://example.test/password/token/synthetic-token?language=en-US") == "synthetic-token")
    }

    @Test func nativeDocumentKeepsTextAndSafeLinksWithoutActiveContent() throws {
        let document = try RichDocument(html: #"<h1>标题</h1><p>A &amp; B <strong>加粗</strong><em>斜体</em></p><ul><li>内容</li></ul><a href='/user?a=1&amp;b=2'>链接</a><script>unsafe-script</script><iframe>unsafe-frame</iframe><svg><text>unsafe-svg</text></svg><img src='https://external.example.test/pixel'>"#, origin: Fixture.endpoints.site)
        #expect(document.plainText.contains("A & B"))
        #expect(document.plainText.contains("• 内容") && !document.plainText.contains("unsafe"))
        #expect(document.runs.contains { $0.bold && $0.text == "加粗" })
        #expect(document.runs.contains { $0.italic && $0.text == "斜体" })
        #expect(document.runs.first { $0.text == "链接" }?.link?.absoluteString == "https://site.example.test/user?a=1&b=2")
    }

    @Test(arguments: ["javascript:alert(1)", "jav&#x61;script:alert(1)", "data:text/html,test", "file:///private/test", "https://user:pass@example.test", "java&#x0a;script:alert(1)"])
    func rejectsActiveAndCredentialBearingLinks(href: String) throws {
        let document = try RichDocument(html: "<a href='\(href)'>text</a>", origin: Fixture.endpoints.site)
        #expect(document.plainText == "text" && document.runs.allSatisfy { $0.link == nil })
    }

    @Test func rejectsOversizeDocumentsAndDoesNotResolveExternalEntities() throws {
        #expect(throws: ClientError.responseTooLarge) {
            try RichDocument(html: String(repeating: "a", count: 1_048_577), origin: Fixture.endpoints.site)
        }
        let document = try RichDocument(html: #"<!DOCTYPE html [<!ENTITY external SYSTEM 'file:///etc/hosts'>]><html><body>&external;</body></html>"#, origin: Fixture.endpoints.site)
        #expect(!document.plainText.contains("127.0.0.1") && !document.plainText.contains("localhost"))
    }
}

@Suite("账户记录与设备操作", .timeLimit(.minutes(1)), .isolatedUserData)
@MainActor
struct AccountHistoryTests {
    private let devices = #"{"items":[{"ip":"192.0.2.1","location":"测试地点","datetime":"2026-10-20 10:00:00","device":"测试设备","app_version":"0.1.1","device_id":"synthetic-device","online":true}],"current_page":1,"last_page":1,"total":1,"per_page":10,"log_keep_days":30}"#

    @Test func deviceHistoryUsesWebsiteAndEncodesSearchAsOneQueryValue() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog), reply("/user/devices", devices)])
        let session = makeSession(transport)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        let result = try await session.history(.devices, page: 1, search: "设备 & page=999#value")
        #expect(result.total == 1 && result.keepDays == 30 && result.rows[0].online == true && result.rows[0].currentDevice)
        let request = try #require(await transport.recorded().last)
        #expect(request.url?.host == "site.example.test")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token")
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(query.count == 3 && query.first { $0.name == "search" }?.value == "设备 & page=999#value")
        #expect(query.first { $0.name == "page" }?.value == "1")
    }

    @Test func expiredCredentialClearsBeforeRecordsAreRequested() async {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        var instant = Date(timeIntervalSince1970: 1_800_000_000)
        let vault = MemoryVault()
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport), vault: vault, now: { instant })
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        instant = Date(timeIntervalSince1970: 5_000_000_000)
        do { _ = try await session.history(.devices, page: 1, search: ""); Issue.record("过期会话不应继续") }
        catch is CancellationError { }
        catch { Issue.record("错误类型不符") }
        #expect(session.phase == .signedOut && vault.value == nil && session.profile == nil)
        #expect(await transport.recorded().count == 2)
    }

    @Test func lateHistoryAfterLogoutIsDiscarded() async {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog), reply("/user/devices", devices, paused: true), reply("/auth/logout", "{}")])
        let session = makeSession(transport)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        let pending = Task { try await session.history(.devices, page: 1, search: "") }
        await transport.waitUntilPaused()
        await session.logout()
        await transport.resume()
        do { _ = try await pending.value; Issue.record("迟到记录不得返回界面") }
        catch is CancellationError { }
        catch { Issue.record("错误类型不符") }
        #expect(session.phase == .signedOut && session.message == nil)
    }

    @Test func expiryDuringRefreshClearsBusyAndDiscardsLateProfile() async {
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/account-status", Fixture.status(), paused: true)
        ])
        var instant = Date(timeIntervalSince1970: 1_800_000_000)
        let vault = MemoryVault()
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport), vault: vault, now: { instant })
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        let refresh = Task { await session.refresh() }
        await transport.waitUntilPaused()
        #expect(session.busy)
        instant = Date(timeIntervalSince1970: 5_000_000_000)
        do { _ = try await session.history(.devices, page: 1, search: ""); Issue.record("过期会话不应继续") }
        catch is CancellationError { }
        catch { Issue.record("错误类型不符") }
        await transport.resume()
        await refresh.value
        #expect(session.phase == .signedOut && !session.busy && session.profile == nil && vault.value == nil)
        #expect(await transport.recorded().count == 3)
    }

    @Test func deviceKickUsesOnlySelectedDeviceAndDoesNotRetry() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog), failure("/user/kick-device", status: 403)])
        let session = makeSession(transport)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        do { _ = try await session.kickDevice("synthetic-other-device"); Issue.record("拒绝结果不应成功") }
        catch { #expect((error as? ClientError) != nil) }
        let requests = await transport.recorded()
        #expect(requests.count == 3 && session.phase == .signedIn)
        let body = try #require(JSONSerialization.jsonObject(with: requests[2].httpBody!) as? [String: String])
        #expect(body == ["device_id": "synthetic-other-device"])
    }

    @Test func malformedPaginationIsRejected() async {
        let malformed = devices.replacingOccurrences(of: #""current_page":1"#, with: #""current_page":0"#)
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog), reply("/user/devices", malformed)])
        let session = makeSession(transport)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        do { _ = try await session.history(.devices, page: 1, search: ""); Issue.record("损坏分页不应被接受") }
        catch { #expect(error as? ClientError == .invalidResponse) }
    }

    @Test func deletedRecordsCanShrinkLastPageBelowRequestedPage() async throws {
        let response = #"{"items":[],"current_page":2,"last_page":1,"total":0,"per_page":10,"log_keep_days":30}"#
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog), reply("/user/login-logs", response)])
        let session = makeSession(transport)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        let history = try await session.history(.loginLogs, page: 2, search: "")
        #expect(history.currentPage == 2 && history.lastPage == 1 && history.rows.isEmpty)
    }
}

@Suite("节点测试", .timeLimit(.minutes(1)), .isolatedUserData) @MainActor
struct NodeProbeTests {
    @Test func signedInStandbyTestsWithoutReportingConnectedOrTakingDeviceSlot() async throws {
        let catalog = #"{"revision":"revision-1","config":{"proxies":[{"name":"node-12","type":"socks5","server":"127.0.0.1","port":9}],"proxy-groups":[{"name":"select","type":"select","proxies":["node-12"]}],"rules":["MATCH,select"]},"node_labels":{"node-12":"测试节点"}}"#
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), reply("/config/clash", catalog),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile.replacingOccurrences(of: "revision-1", with: "revision-2")),
            reply("/config/clash", catalog.replacingOccurrences(of: "revision-1", with: "revision-2"))
        ])
        let driver = RecordingTunnelDriver(); driver.supportsStandby = true
        let value = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                  vault: MemoryVault(), connection: ConnectionController(driver: driver), nodeProbes: NodeProbeState(defaults: nil))
        await value.restore()
        await value.login(email: "member@example.test", password: "synthetic-password")
        try await value.ensureControlPlane()
        #expect(value.connection?.controlPlaneReady == true && value.connection?.state == .disconnected)
        driver.controlResponses = [Data(#"{"running":false,"failed":false,"delay":45,"speed":0}"#.utf8)]
        let result = try await value.measureNode("node-12", kind: .delay)
        #expect(result.delay == 45 && driver.starts.isEmpty && driver.standbyStarts.count == 1)
        await value.refresh()
        while driver.standbyStarts.count < 2 || value.connection?.controlPlaneReady != true { await Task.yield() }
        #expect(driver.standbyStarts.count == 2 && driver.stopCount == 1 && value.connection?.controlPlaneReady == true)
        #expect(value.nodeProbes.result("node-12", kind: .delay)?.delay == 45)
        let requests = await transport.recorded()
        #expect(requests.filter { $0.url?.path.hasSuffix("/user/profile") == true }.allSatisfy {
            $0.value(forHTTPHeaderField: "X-ECY-Connected") == nil && $0.value(forHTTPHeaderField: "X-ECY-Node-Used") == nil
        })
        let profile = try #require(driver.standbyStarts.first?.configuration)
        let config = try #require(JSONSerialization.jsonObject(with: profile) as? [String: Any])
        #expect(config["mixed-port"] as? Int == 0 && config["external-controller"] as? String == "")
        #expect((config["tun"] as? [String: Any])?["enable"] as? Bool == false)
        value.connection?.disconnect()
        #expect(value.nodeProbes.values.isEmpty)
    }

    @Test func changedRevisionOnlyUpdatesStandbyNodes() async throws {
        let catalog = #"{"revision":"revision-1","config":{"proxies":[{"name":"node-12","type":"socks5","server":"127.0.0.1","port":9}],"proxy-groups":[{"name":"select","type":"select","proxies":["node-12"]}],"rules":["MATCH,select"]},"node_labels":{"node-12":"测试节点"}}"#
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), reply("/config/clash", catalog),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile.replacingOccurrences(of: "revision-1", with: "revision-2")),
            reply("/config/clash", catalog.replacingOccurrences(of: "revision-1", with: "revision-2"))
        ])
        let driver = RecordingTunnelDriver(); driver.supportsStandby = true; driver.updatesNodes = true
        let value = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                  vault: MemoryVault(), connection: ConnectionController(driver: driver), nodeProbes: NodeProbeState(defaults: nil))
        await value.restore()
        await value.login(email: "member@example.test", password: "synthetic-password")
        try await value.ensureControlPlane()
        await value.refresh()
        while driver.nodeUpdates.isEmpty { await Task.yield() }
        #expect(driver.nodeUpdates.count == 1 && driver.standbyStarts.count == 1 && driver.stopCount == 0)
        #expect(value.connection?.controlPlaneReady == true && value.connection?.state == .disconnected)
        let config = try #require(JSONSerialization.jsonObject(with: driver.nodeUpdates[0].configuration) as? [String: Any])
        #expect((config["tun"] as? [String: Any])?["enable"] as? Bool == false)
        value.connection?.disconnect()
    }

    @Test func unchangedRevisionRefreshStillRestoresStandby() async throws {
        let catalog = #"{"revision":"revision-1","config":{"proxies":[{"name":"node-12","type":"socks5","server":"127.0.0.1","port":9}],"proxy-groups":[{"name":"select","type":"select","proxies":["node-12"]}],"rules":["MATCH,select"]},"node_labels":{"node-12":"测试节点"},"offline_authorization":{"issued_at":\#(Fixture.fetchedAt)}}"#
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), reply("/config/clash", catalog),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile)
        ])
        let driver = RecordingTunnelDriver(); driver.supportsStandby = true
        let value = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                  vault: MemoryVault(), connection: ConnectionController(driver: driver), nodeProbes: NodeProbeState(defaults: nil))
        await value.restore()
        await value.login(email: "member@example.test", password: "synthetic-password")
        try await value.ensureControlPlane()
        let started = driver.standbyStarts.count
        value.connection?.disconnect()
        #expect(value.connection?.controlPlaneReady == false)
        await value.refresh()
        while driver.standbyStarts.count == started || value.connection?.controlPlaneReady != true { await Task.yield() }
        #expect(driver.standbyStarts.count == started + 1)
        #expect(await transport.recorded().filter { $0.url?.path.hasSuffix("/config/clash") == true }.count == 1)
        value.connection?.disconnect()
    }

    @Test func tunSettingsWhileDisconnectedKeepStandbyKernel() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let driver = RecordingTunnelDriver(); driver.supportsStandby = true
        let value = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                  vault: MemoryVault(), connection: ConnectionController(driver: driver), nodeProbes: NodeProbeState(defaults: nil))
        await value.restore()
        await value.login(email: "member@example.test", password: "synthetic-password")
        try await value.ensureControlPlane()
        value.preferences.tunEnabled.toggle()
        try await value.applyTunSettings()
        #expect(driver.standbyStarts.count == 1 && driver.stopCount == 0)
        #expect(value.connection?.state == .disconnected && value.connection?.controlPlaneReady == true)
        value.connection?.disconnect()
    }

    private func session(_ transport: FakeTransport, driver: RecordingTunnelDriver, probes: NodeProbeState? = nil) async -> ClientSession {
        let value = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                  vault: MemoryVault(), connection: ConnectionController(driver: driver), nodeProbes: probes ?? NodeProbeState(defaults: nil))
        await value.restore()
        await value.login(email: "member@example.test", password: "synthetic-password")
        driver.statusChanged?(.connected)
        return value
    }
    // 新配置要等运行中的内核实际加载成功才替换上一份目录与缓存：热更新失败保留旧的，下次刷新重试
    @Test func failedHotUpdateKeepsPreviousCatalogAndRetries() async throws {
        let next = Fixture.catalog.replacingOccurrences(of: "revision-1", with: "revision-2")
        let changed = Fixture.profile.replacingOccurrences(of: "revision-1", with: "revision-2")
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", changed), reply("/config/clash", next),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", changed), reply("/config/clash", next)])
        let driver = RecordingTunnelDriver(); driver.updatesNodes = true; driver.nodeUpdateFailure = .control
        let value = await session(transport, driver: driver)
        await value.refresh()
        #expect(value.catalog?.revision == "revision-1" && value.nodesError != nil && driver.starts.isEmpty)
        driver.nodeUpdateFailure = nil
        await value.refresh()
        #expect(value.catalog?.revision == "revision-2" && !driver.nodeUpdates.isEmpty && driver.starts.isEmpty)
    }

    @Test func revisionArrivingWhileConnectingIsAppliedOnceConnected() async throws {
        let next = Fixture.catalog.replacingOccurrences(of: "revision-1", with: "revision-2")
        let changed = Fixture.profile.replacingOccurrences(of: "revision-1", with: "revision-2")
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", changed), reply("/config/clash", next),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", changed), reply("/config/clash", next)])
        let driver = RecordingTunnelDriver(); driver.updatesNodes = true
        let value = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                  vault: MemoryVault(), connection: ConnectionController(driver: driver), nodeProbes: NodeProbeState(defaults: nil))
        await value.restore()
        await value.login(email: "member@example.test", password: "synthetic-password")
        await value.connect()
        #expect(value.connection?.state == .connecting && driver.starts.count == 1)
        await value.refresh()
        #expect(value.catalog?.revision == "revision-1")
        driver.statusChanged?(.connected)
        await value.refresh()
        #expect(value.catalog?.revision == "revision-2" && driver.nodeUpdates.last.map { $0.owner == driver.starts[0].owner } == true && driver.starts.count == 1)
    }

    @Test func acknowledgingKickWaitsForBackgroundRefresh() async throws {
        let kicked = Fixture.profile.replacingOccurrences(of: #""plan":null"#, with: #""plan":null,"device_kick_notice":true,"device_kick_reason":"limit""#)
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/account-status", Fixture.status(), paused: true), reply("/user/profile", kicked),
            reply("/user/device-kick-ack", "{}"), reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile)])
        let value = makeSession(transport)
        await value.restore()
        await value.login(email: "member@example.test", password: "synthetic-password")
        #expect(value.phase == .signedIn)
        let refresh = Task { await value.refresh(silently: true) }
        await transport.waitUntilPaused()
        let acknowledge = Task { try await value.acknowledgeDeviceKick() }
        try await Task.sleep(for: .milliseconds(150))
        await transport.resume()
        await refresh.value
        try await acknowledge.value
        #expect(value.profile?.deviceKickNotice != true)
        #expect(await transport.recorded().contains { $0.url?.path == "/api/client/v1/user/device-kick-ack" })
    }

    @Test func deniedQuotaNeverStartsProbe() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/speed-test", #"{"allowed":[],"denied":[{"proxy_name":"node-12","msg":"合成额度已用完"}]}"#)])
        let driver = RecordingTunnelDriver()
        let value = await session(transport, driver: driver)
        await #expect(throws: ClientError.input("合成额度已用完")) { try await value.measureNode("node-12", kind: .speed) }
        #expect(driver.commands.isEmpty && value.nodeProbes.testing.isEmpty)
        let request = try #require(await transport.recorded().last)
        let body = try JSONDecoder().decode([String: [String]].self, from: #require(request.httpBody))
        #expect(body == ["proxy_names": ["node-12"]])
    }
    @Test func successReportsOnlyMeasuredNodeAndBytes() async throws {
        let allowance = #"{"allowed":["node-12"],"denied":[]}"#
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/speed-test", allowance), reply("/user/speed-test", allowance)])
        let driver = RecordingTunnelDriver()
        driver.controlResponses = [Data(#"{"running":true,"failed":false,"delay":0,"speed":0}"#.utf8),
                                   Data(#"{"running":false,"failed":false,"delay":0,"speed":900000}"#.utf8)]
        let value = await session(transport, driver: driver)
        let result = try await value.measureNode("node-12", kind: .speed)
        #expect(result.speed == 900000 && driver.commands.map(\.action) == [.probe, .probes])
        #expect(driver.commands.allSatisfy { $0.node == "node-12" && $0.scope == "speed" })
        #expect(value.nodeProbes.result("node-12", kind: .speed)?.speed == 900000 && value.nodeProbes.testing.isEmpty)
        let request = try #require(await transport.recorded().last)
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]])
        #expect(body["results"]?.count == 1 && body["results"]?.first?["proxy_name"] as? String == "node-12")
        #expect(body["results"]?.first?["bytes_per_second"] as? Int == 900000)
    }
    @Test func logoutDuringQuotaCheckCannotStartOrPublishOldProbe() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/speed-test", #"{"allowed":["node-12"],"denied":[]}"#, paused: true), reply("/auth/logout", "{}")])
        let driver = RecordingTunnelDriver()
        let value = await session(transport, driver: driver)
        let task = Task { try await value.measureNode("node-12", kind: .speed) }
        await transport.waitUntilPaused()
        await value.logout()
        await transport.resume()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(driver.commands.isEmpty && value.nodeProbes.values.isEmpty && value.nodeProbes.testing.isEmpty)
    }
    @Test func automaticGroupTestsResolvedMembersOnceBeforeReselecting() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let driver = RecordingTunnelDriver()
        driver.controlResponses = [
            Data(#"{"running":false,"failed":true,"delay":0,"speed":0}"#.utf8),
            Data(#"{"running":false,"failed":false,"delay":45,"speed":0}"#.utf8),
            Data(#"{"running":false,"failed":false,"delay":0,"speed":0}"#.utf8)
        ]
        let value = await session(transport, driver: driver)
        let group = NodeSelectionGroup(id: "automatic", members: ["nested", "node-12", "node-13"], type: "url-test")
        _ = try await value.measureGroup(group, selections: ["nested": "node-12"], kind: .delay)
        #expect(driver.commands.filter { $0.scope == "delay" }.map(\.node).sorted() == ["node-12", "node-13"])
        #expect(driver.commands.last?.scope == "reselect" && driver.commands.last?.node == "automatic")
        #expect(value.nodeProbes.testing.isEmpty && value.nodeProbes.testingGroups.isEmpty)
    }
    @Test func concurrentGroupsShareEightDelaySlotsAndDoNotReselectManualGroups() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let driver = RecordingTunnelDriver()
        driver.controlDelay = .milliseconds(20)
        driver.controlResponses = Array(repeating: Data(#"{"running":false,"failed":false,"delay":45,"speed":0}"#.utf8), count: 20)
        let value = await session(transport, driver: driver)
        let first = NodeSelectionGroup(id: "first", members: (1...12).map { "node-\($0)" }, type: "select")
        let second = NodeSelectionGroup(id: "second", members: (9...20).map { "node-\($0)" }, type: "select")
        async let a = value.measureGroup(first, selections: [:], kind: .delay)
        async let b = value.measureGroup(second, selections: [:], kind: .delay)
        _ = try await (a, b)
        #expect(driver.maximumActiveControls <= 8)
        #expect(Set(driver.commands.map(\.node)).count == 20)
        #expect(driver.commands.allSatisfy { $0.scope == "delay" })
        #expect(value.nodeProbes.testing.isEmpty && value.nodeProbes.testingGroups.isEmpty)
    }
    @Test func groupSpeedReservesOneBatchAndSkipsDeniedAndNonOfficialMembers() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/speed-test", #"{"allowed":["node-12"],"denied":[{"proxy_name":"node-13","msg":"额度已用完","reset_at":4102444800}]}"#),
            reply("/user/speed-test", #"{"allowed":["node-12"],"denied":[]}"#)])
        let driver = RecordingTunnelDriver()
        driver.controlResponses = [Data(#"{"running":false,"failed":false,"delay":0,"speed":900000}"#.utf8)]
        let value = await session(transport, driver: driver)
        let group = NodeSelectionGroup(id: "manual", members: ["nested", "node-12", "DIRECT", "node-13"], type: "select")
        let notice = try await value.measureGroup(group, selections: ["nested": "node-12"], kind: .speed)
        #expect(notice == "已跳过 1 个达到测速次数上限的节点")
        #expect(driver.commands.map(\.node) == ["node-12"])
        let calls = await transport.recorded().filter { $0.url?.path.hasSuffix("/speed-test") == true }
        #expect(calls.count == 2)
        let body = try JSONDecoder().decode([String: [String]].self, from: #require(calls.first?.httpBody))
        #expect(body == ["proxy_names": ["node-12", "node-13"]])
        #expect(value.nodeProbes.testing.isEmpty && value.nodeProbes.testingGroups.isEmpty)
    }
    @Test func disconnectDuringQuotaCheckCannotResumeAfterReconnection() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/speed-test", #"{"allowed":["node-12"],"denied":[]}"#, paused: true)])
        let driver = RecordingTunnelDriver()
        let value = await session(transport, driver: driver)
        let task = Task { try await value.measureNode("node-12", kind: .speed) }
        await transport.waitUntilPaused()
        value.connection?.disconnect()
        driver.statusChanged?(.connected)
        await transport.resume()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(driver.commands.isEmpty && value.nodeProbes.values.isEmpty && value.nodeProbes.testing.isEmpty)
    }
    @Test func unavailableReportDoesNotEraseMeasuredSpeed() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/speed-test", #"{"allowed":["node-12"],"denied":[]}"#), failure("/user/speed-test", status: 503)])
        let driver = RecordingTunnelDriver()
        driver.controlResponses = [Data(#"{"running":false,"failed":false,"delay":0,"speed":900000}"#.utf8)]
        let value = await session(transport, driver: driver)
        for _ in 0..<4 { value.nodeProbes.recordSpeed("node-12") }
        let result = try await value.measureNode("node-12", kind: .speed)
        #expect(result.speed == 900000 && !result.failed)
        #expect(!value.nodeProbes.canTestSpeed("node-12"))
        await #expect(throws: ClientError.input("该节点 1 小时内测速已达 5 次，请稍后再试")) { try await value.measureNode("node-12", kind: .speed) }
        #expect(await transport.recorded().count == 4 && driver.commands.count == 1)
    }
    @Test func speedQuotaPersistsPerAccountAndExpires() {
        let suite = "ECYCloud.ProbeQuotaTest.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var instant = Date(timeIntervalSince1970: 1_800_000_000)
        let probes = NodeProbeState(defaults: defaults, now: { instant })
        probes.configure(site: Fixture.endpoints.site, userID: 7)
        for _ in 0..<5 { probes.recordSpeed("node-12") }
        let restored = NodeProbeState(defaults: defaults, now: { instant })
        restored.configure(site: Fixture.endpoints.site, userID: 7)
        #expect(!restored.canTestSpeed("node-12"))
        restored.configure(site: Fixture.endpoints.site, userID: 8)
        #expect(restored.canTestSpeed("node-12"))
        restored.configure(site: Fixture.endpoints.site, userID: 7)
        #expect(!restored.canTestSpeed("node-12"))
        instant.addTimeInterval(3601)
        #expect(restored.canTestSpeed("node-12"))
        restored.exhaustSpeed("node-12", resetAt: instant.timeIntervalSince1970 + 10)
        #expect(!restored.canTestSpeed("node-12"))
        instant.addTimeInterval(11)
        #expect(restored.canTestSpeed("node-12"))
    }
    @Test func failedSpeedDoesNotConsumeLocalQuota() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/speed-test", #"{"allowed":["node-12"],"denied":[]}"#)])
        let driver = RecordingTunnelDriver()
        driver.controlResponses = [Data(#"{"running":false,"failed":true,"delay":0,"speed":0}"#.utf8)]
        let value = await session(transport, driver: driver)
        for _ in 0..<4 { value.nodeProbes.recordSpeed("node-12") }
        await #expect(throws: ClientError.input("测速失败")) { try await value.measureNode("node-12", kind: .speed) }
        #expect(value.nodeProbes.canTestSpeed("node-12"))
        #expect(await transport.recorded().count == 3)
    }
    // 节点副本超过内核装载上限时内核里只有一部分节点：选用没装入的节点先让内核重读节点文件再选，
    // 测试没装入的节点只改探测节点文件；两者都不重启内核
    @Test func nodesMissingFromTheKernelLoadBeforeSelectionAndProbing() async throws {
        let count = NodeWorkingSet.copyBudget + 100
        let nodes = (1...count).map { #"{"name":"node-\#($0)","type":"ss"}"# }.joined(separator: ",")
        let catalog = #"{"revision":"big","config":{"proxies":[],"proxy-providers":{"ecy-panel-nodes":{"type":"file","path":"ecy-panel-nodes.json","payload":[\#(nodes)]}},"proxy-groups":[{"name":"主节点","type":"select","use":["ecy-panel-nodes"]}],"rules":["MATCH,主节点"]},"node_labels":{},"offline_authorization":{"issued_at":\#(Fixture.fetchedAt)}}"#
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", catalog)])
        let driver = RecordingTunnelDriver(); driver.updatesNodes = true
        let value = await session(transport, driver: driver)
        let snapshot = Data(#"{"upload":0,"download":0,"uploadTotal":0,"downloadTotal":0,"connections":[],"total":0,"page":1,"selections":{},"groups":[{"id":"主节点","members":["node-1"],"type":"select"},{"id":"GLOBAL","members":["node-1","node-\#(count)","node-\#(count - 1)"],"type":"select"}],"memory":0,"active":0,"closed":0,"mode":"rule"}"#.utf8)
        func payload(_ provider: String) throws -> [String] {
            let config = try JSONSerialization.jsonObject(with: #require(driver.nodeUpdates.last).configuration) as! [String: Any]
            return ((config["proxy-providers"] as! [String: [String: Any]])[provider]!["payload"] as! [[String: Any]]).map { $0["name"] as! String }
        }
        #expect(value.catalog?.partial == true && value.catalog?.groups.first?.members.count == count)
        driver.controlResponses = [snapshot]
        try await value.selectActiveNode(group: "主节点", node: "node-\(count)")
        #expect(driver.commands.map(\.action) == [.snapshot, .select] && driver.nodeUpdates.count == 1 && driver.starts.isEmpty)
        let loaded = try payload("ecy-panel-nodes"), idle = try payload(NodeWorkingSet.probeProvider)
        #expect(loaded.contains("node-\(count)") && value.recentNodes == ["node-\(count)"])
        #expect(!loaded.contains("node-\(count - 1)") && idle == ["ecy-panel-empty"])
        driver.commands = []
        driver.controlResponses = [snapshot, Data(#"{"running":false,"failed":false,"delay":42,"speed":0}"#.utf8)]
        #expect(try await value.measureNode("node-\(count - 1)", kind: .delay).delay == 42)
        #expect(driver.commands.map(\.action) == [.snapshot, .probe] && driver.nodeUpdates.count == 2 && driver.starts.isEmpty)
        let probed = try payload(NodeWorkingSet.probeProvider), kept = try payload("ecy-panel-nodes")
        #expect(probed == ["node-\(count - 1)"] && kept == loaded)
        driver.commands = []
        driver.controlResponses = [snapshot, Data(#"{"ok":true}"#.utf8), snapshot, Data(#"{"running":false,"failed":false,"delay":7,"speed":0}"#.utf8)]
        try await value.selectActiveNode(group: "主节点", node: "node-1")
        _ = try await value.measureNode("node-1", kind: .delay)
        #expect(driver.commands.map(\.action) == [.snapshot, .select, .snapshot, .probe] && driver.nodeUpdates.count == 2)
        // 内核没能装入时撤回：留在名单里的话之后每次装配都带着它
        driver.updatesNodes = false
        driver.controlResponses = [snapshot]
        await #expect(throws: TunnelError.control) { try await value.selectActiveNode(group: "主节点", node: "node-\(count - 2)") }
        #expect(value.recentNodes == ["node-\(count)"])
    }
    @Test func selectingNodeGoesStraightToKernelAndLargeRepliesAreAccepted() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let driver = RecordingTunnelDriver()
        let value = await session(transport, driver: driver)
        try await value.selectActiveNode(group: "主节点", node: "node-12")
        #expect(driver.commands.map(\.action) == [.select] && value.nodeSelections["主节点"] == "node-12")
        let large = try JSONSerialization.data(withJSONObject: ["members": (1...8000).map { "node-\($0)" }])
        #expect(large.count > 65536)
        driver.controlResponses = [large]
        #expect(try await value.connection?.request(.init(.version)) == large)
    }

    @Test func connectRunsDuringBackgroundRefreshAndIgnoresRepeatedTaps() async throws {
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            .init(path: "/user/account-status", result: .success(Fixture.response(Fixture.status())), paused: true), reply("/user/profile", Fixture.profile),
            .init(path: "/user/account-status", result: .success(Fixture.response(Fixture.status())), paused: true), reply("/user/profile", Fixture.profile)
        ])
        let driver = RecordingTunnelDriver()
        let value = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                  vault: MemoryVault(), connection: ConnectionController(driver: driver), nodeProbes: NodeProbeState(defaults: nil))
        await value.restore()
        await value.login(email: "member@example.test", password: "synthetic-password")
        let background = Task { await value.refresh(silently: true) }
        await transport.waitUntilPaused()
        #expect(value.busy)
        await value.connect()
        #expect(driver.starts.count == 1)
        await transport.resume()
        await background.value
        value.connection?.disconnect()
        let first = Task { await value.connect() }
        await transport.waitUntilPaused()
        await value.connect()
        #expect(driver.starts.count == 1)
        await transport.resume()
        await first.value
        #expect(driver.starts.count == 2)
        value.connection?.disconnect()
    }

    @Test func connectWithoutNodesExplainsWhy() async throws {
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), failure("/config/clash", status: 500),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile), failure("/config/clash", status: 500)
        ])
        let driver = RecordingTunnelDriver()
        let value = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                  vault: MemoryVault(), connection: ConnectionController(driver: driver), nodeProbes: NodeProbeState(defaults: nil))
        await value.restore()
        await value.login(email: "member@example.test", password: "synthetic-password")
        #expect(value.catalog == nil && value.nodesError != nil)
        await value.connect()
        #expect(driver.starts.isEmpty && value.message != nil && value.message == value.nodesError)
    }

    // 期望值由 Flutter SDK 的 Dart 原样运行 auth_controller.dart 的 _asOrigin 与 _accountDirKey 得出
    @Test(arguments: [
        ("https://site.example.test", "member@example.test", "73a246adf91c549c82079e4783ce5407fea9abf7a0b5b6517b1bb9d10110cd99"),
        ("https://site.example.test", "Member@Example.TEST", "73a246adf91c549c82079e4783ce5407fea9abf7a0b5b6517b1bb9d10110cd99"),
        ("https://site.example.test", "  member@example.test \t", "73a246adf91c549c82079e4783ce5407fea9abf7a0b5b6517b1bb9d10110cd99"),
        ("https://site.example.test", "用户@例子.测试", "8d91174e8006cfe308bbc098367407ebd351289f2317ca0325d5e5a8fc54af25"),
        ("https://site.example.test", "ÄÖÜ.Straße@Example.test", "4dafcecb80eb86fafa9a8937858eeb76491a6d8e36a7f3affa60ee5188c9ec84"),
        ("https://site.example.test", "a\"b\\c/d@example.test", "38b340e0598685a6fa8028eafe283801bbd2c0adb13052b83fc2e62f266b7b7e"),
        ("https://site.example.test:443", "member@example.test", "73a246adf91c549c82079e4783ce5407fea9abf7a0b5b6517b1bb9d10110cd99"),
        ("https://site.example.test:8443", "member@example.test", "f64b5ae609598edb4cbd817cc52bb96085fde67e8a4a2256197c9702e764527a"),
        ("https://site.example.test/", "member@example.test", "73a246adf91c549c82079e4783ce5407fea9abf7a0b5b6517b1bb9d10110cd99"),
        ("https://Site.EXAMPLE.test", "member@example.test", "73a246adf91c549c82079e4783ce5407fea9abf7a0b5b6517b1bb9d10110cd99"),
        ("https://site.example.test/panel/path?x=1", "member@example.test", "73a246adf91c549c82079e4783ce5407fea9abf7a0b5b6517b1bb9d10110cd99")
    ]) func accountKeyMatchesFlutterByteForByte(site: String, email: String, expected: String) throws {
        #expect(ClientSession.accountKey(site: try #require(URL(string: site)), email: email) == expected)
        let endpoints = try PanelEndpoints(site: site, config: "https://config.example.test")
        #expect(ClientSession.accountKey(site: endpoints.site, email: email) == expected)
    }

    @Test func leasesUseFlutterAccountKeyAcrossLoginsAndLogoutClearsOnlyThatAccount() async throws {
        let expected = "73a246adf91c549c82079e4783ce5407fea9abf7a0b5b6517b1bb9d10110cd99"
        #expect(ClientSession.accountKey(site: URL(string: "https://site.example.test")!, email: "member@example.test") == expected)
        #expect(ClientSession.accountKey(site: URL(string: "https://site.example.test:443")!, email: " Member@Example.TEST ") == expected)
        #expect(ClientSession.accountKey(site: URL(string: "https://Site.Example.test:8443")!, email: "member@example.test")
                == "f64b5ae609598edb4cbd817cc52bb96085fde67e8a4a2256197c9702e764527a")
        let renewed = Fixture.login.replacingOccurrences(of: "synthetic-token", with: "renewed-token")
        let transport = FakeTransport([
            reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile), reply("/auth/logout", "{}"),
            reply("/auth/login", renewed), reply("/config/clash", Fixture.catalog),
            reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile)
        ])
        let driver = RecordingTunnelDriver()
        let value = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                  vault: MemoryVault(), connection: ConnectionController(driver: driver), nodeProbes: NodeProbeState(defaults: nil))
        await value.restore()
        await value.login(email: "member@example.test", password: "synthetic-password")
        await value.connect()
        await value.logout()
        while driver.clearedAccounts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        await value.login(email: "member@example.test", password: "synthetic-password")
        await value.connect()
        #expect(driver.starts.count == 2 && driver.starts.allSatisfy { $0.cacheKey == expected })
        #expect(driver.starts[0].owner != driver.starts[1].owner && driver.clearedAccounts == [expected])
        value.connection?.disconnect()
    }

    @Test func systemProxyChangeDoesNotRestartKernel() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let driver = RecordingTunnelDriver()
        let value = await session(transport, driver: driver)
        let stops = driver.stopCount
        value.preferences.systemProxy = false
        try await value.applySystemProxySettings()
        #expect(driver.systemProxyChanges == [false] && driver.stopCount == stops && driver.starts.isEmpty)
        #expect(value.connection?.state == .connected)
    }

    @Test func kernelControlFailuresStayOnTheirOwnView() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let driver = RecordingTunnelDriver()
        let value = await session(transport, driver: driver)
        driver.controlFailure = .control
        await #expect(throws: TunnelError.control) { try await value.measureNode("node-12", kind: .delay) }
        await #expect(throws: TunnelError.control) { try await value.tunnelSnapshot() }
        await #expect(throws: TunnelError.control) { try await value.tunnelLogs() }
        #expect(value.message == nil && value.nodeProbes.result("node-12", kind: .delay)?.failed == true)
    }

    // 首页与节点页轮询快照：延迟没变就不写入探测状态，否则每次轮询都让读延迟的全部视图重算
    @Test func unchangedSnapshotDelaysDoNotNotifyObservers() async throws {
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let driver = RecordingTunnelDriver()
        let value = await session(transport, driver: driver)
        func snapshot(_ delay: Int) -> Data {
            Data(#"{"upload":0,"download":0,"uploadTotal":0,"downloadTotal":0,"connections":[],"total":0,"page":1,"selections":{},"groups":[],"delays":{"node-12":\#(delay)},"memory":0,"active":0,"closed":0,"mode":"rule"}"#.utf8)
        }
        driver.controlResponses = [snapshot(80), snapshot(80), snapshot(95)]
        _ = try await value.tunnelSnapshot()
        #expect(value.nodeProbes.result("node-12", kind: .delay)?.delay == 80)
        nonisolated(unsafe) var notified = false
        withObservationTracking { _ = value.nodeProbes.result("node-12", kind: .delay) } onChange: { notified = true }
        _ = try await value.tunnelSnapshot()
        #expect(!notified)
        _ = try await value.tunnelSnapshot()
        #expect(notified && value.nodeProbes.result("node-12", kind: .delay)?.delay == 95)
    }
}

@Suite("账户资料修改", .timeLimit(.minutes(1)), .isolatedUserData) @MainActor
struct AccountEditTests {
    @Test func liveModePersistsOnlyAfterCoreAcceptsTheChange() async throws {
        let suite = "ECYCloud.ModeTest.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ClientPreferences(defaults: defaults)
        let transport = FakeTransport([reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog)])
        let driver = RecordingTunnelDriver()
        let connection = ConnectionController(driver: driver)
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                    vault: MemoryVault(), connection: connection, preferences: preferences)
        await session.restore()
        await session.login(email: "member@example.test", password: "synthetic-password")
        driver.statusChanged?(.connected)
        driver.controlFailure = .control
        await #expect(throws: TunnelError.control) { try await session.setMode(.direct) }
        #expect(preferences.mode == .rule)
        driver.controlFailure = nil
        try await session.setMode(.global)
        #expect(preferences.mode == .global && driver.commands.last?.mode == "global")
        #expect(connection.state == .connected && driver.starts.isEmpty)
        connection.disconnect()
        let count = driver.commands.count
        try await session.setMode(.direct)
        #expect(preferences.mode == .direct && driver.commands.count == count)
    }

    @Test func passwordSuccessClearsCredentialsAndStopsTunnel() async throws {
        let transport = FakeTransport([reply("/auth/options", Fixture.options), reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog), reply("/user/password", "{}")])
        let driver = RecordingTunnelDriver(), vault = MemoryVault()
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport), vault: vault, connection: ConnectionController(driver: driver))
        await session.start()
        await session.login(email: "member@example.test", password: "synthetic-login")
        let stops = driver.stopCount
        try await session.updatePassword(old: "synthetic-old", password: "synthetic-new", confirmation: "synthetic-new")
        #expect(session.phase == .signedOut && session.profile == nil && session.catalog == nil && vault.value == nil && !session.busy)
        #expect(driver.stopCount == stops + 1)
        let request = try #require(await transport.recorded().last)
        let body = try JSONDecoder().decode([String: String].self, from: #require(request.httpBody))
        #expect(body == ["oldpwd": "synthetic-old", "pwd": "synthetic-new", "repwd": "synthetic-new"])
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token")
    }
    @Test func passwordFailureKeepsSessionAndRedactsBeforeTruncation() async throws {
        let secret = String(repeating: "synthetic-long-password-", count: 30)
        let errorBody = try JSONSerialization.data(withJSONObject: ["ret": 0, "msg": "failure " + secret])
        let transport = FakeTransport([reply("/auth/options", Fixture.options), reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog), .init(path: "/user/password", result: .success(HTTPResult(data: errorBody, status: 200)))])
        let session = makeSession(transport)
        await session.start()
        await session.login(email: "member@example.test", password: "synthetic-login")
        do { try await session.updatePassword(old: secret, password: "synthetic-new", confirmation: "synthetic-new"); Issue.record("未拒绝密码修改") }
        catch { #expect(error.localizedDescription == "failure [已隐藏]") }
        #expect(session.phase == .signedIn && !session.busy)
    }
    @Test func usernameUsesServerProfileAndRejectsInvalidLocalInput() async throws {
        let updated = Fixture.profile.replacingOccurrences(of: "测试账户", with: "新用户名")
        let transport = FakeTransport([reply("/auth/options", Fixture.options), reply("/auth/login", Fixture.login), reply("/config/clash", Fixture.catalog), reply("/user/username", "{}"), reply("/user/profile", updated)])
        let session = makeSession(transport)
        await session.start(); await session.login(email: "member@example.test", password: "synthetic-login")
        do { _ = try await session.updateUsername("1234"); Issue.record("接受了纯数字用户名") } catch { }
        _ = try await session.updateUsername(" 新用户名 ")
        #expect(session.profile?.userName == "新用户名" && !session.busy)
        let request = await transport.recorded()[3]
        let body = try JSONDecoder().decode([String: String].self, from: #require(request.httpBody))
        #expect(body == ["newusername": "新用户名"])
    }
}

@Suite("原生业务契约与会话边界", .timeLimit(.minutes(1)), .isolatedUserData)
@MainActor
struct BusinessSessionTests {
    private func restored(_ steps: [FakeTransport.Step]) async -> (ClientSession, FakeTransport) {
        let vault = MemoryVault(); vault.value = Fixture.stored
        let transport = FakeTransport([reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile), reply("/config/clash", Fixture.catalog)] + steps)
        let session = makeSession(transport, vault: vault); await session.start()
        #expect(session.phase == .signedIn)
        return (session, transport)
    }
    @Test func strategySavesOnlyTheSelectedSectionAndPreservesExplicitClears() async throws {
        let (session, transport) = await restored([
            reply("/user/subscription-config", "{}"), reply("/config/clash", Fixture.catalog),
            reply("/user/subscription-config", "{}"), reply("/config/clash", Fixture.catalog),
            reply("/user/subscription-config", "{}"), reply("/config/clash", Fixture.catalog)
        ])
        _ = try await session.saveSubscriptionStrategy(disabled: ["synthetic-group"])
        _ = try await session.saveSubscriptionStrategy(hosts: "", rules: "DOMAIN,example.test,DIRECT")
        _ = try await session.saveSubscriptionStrategy(providers: [])
        let requests = await transport.recorded()
        let bodies = try [3, 5, 7].map { try JSONDecoder().decode([String: String].self, from: #require(requests[$0].httpBody)) }
        #expect(bodies[0] == ["disabled_groups": "[\"synthetic-group\"]"])
        #expect(bodies[1] == ["custom_hosts": "", "custom_rules": "DOMAIN,example.test,DIRECT"])
        #expect(bodies[2] == ["custom_rule_providers": "[]"])
        #expect(requests[3].value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token")
    }
    @Test func lateStrategySaveCannotRefreshNodesAfterLogout() async throws {
        let (session, transport) = await restored([
            reply("/user/subscription-config", "{}", paused: true), reply("/auth/logout", "{}")
        ])
        let work = Task { try await session.saveSubscriptionStrategy(disabled: []) }
        await transport.waitUntilPaused(); await session.logout(); await transport.resume()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(await transport.recorded().count == 5)
        #expect(session.catalog == nil)
    }
    @Test func ticketTextIsEscapedBeforeSubmitting() async throws {
        let (session, transport) = await restored([reply("/tickets", #"{"ticket_id":42}"#)])
        let id = try await session.createTicket(title: "Synthetic <title>", text: "<script>alert('x')</script>\n&文字")
        #expect(id == 42)
        let request = try #require(await transport.recorded().last)
        let body = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: String])
        #expect(body["title"] == "Synthetic <title>")
        #expect(body["content"] == "&lt;script&gt;alert(&#39;x&#39;)&lt;/script&gt;<br>&amp;文字")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token")
    }
    @Test func ticketLengthAndWhitespaceAreRejectedWithoutRequest() async throws {
        let (session, transport) = await restored([])
        for text in ["  \n", String(repeating: "字", count: 1001)] {
            await #expect(throws: ClientError.self) { try await session.createTicket(title: "test", text: text) }
        }
        #expect(await transport.recorded().count == 3)
    }
    @Test func restrictedAccountCanReadItsTicketsButNotOtherPages() async throws {
        let vault = MemoryVault(); vault.value = Fixture.stored
        let transport = FakeTransport([reply("/user/account-status", Fixture.status(0)), reply("/tickets", #"{"tickets":[],"banned":false,"enable_ticket":true,"current_page":1,"last_page":1,"total":0,"per_page":10}"#)])
        let session = makeSession(transport, vault: vault); await session.start()
        let tickets = try await session.tickets(page: 1, search: "")
        #expect(tickets.total == 0)
        await #expect(throws: CancellationError.self) { try await session.trafficHistory() }
        #expect(await transport.recorded().count == 2)
    }
    @Test func staleAnnouncementResponseIsDiscardedOnLogout() async throws {
        let (session, transport) = await restored([reply("/announcements", #"{"announcements":[],"popup":null}"#, paused: true), reply("/auth/logout", "{}")])
        let task = Task { try await session.announcements() }
        await transport.waitUntilPaused(); await session.logout(); await transport.resume()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(session.phase == .signedOut)
    }
    @Test func emailSuccessClearsSessionAndFailureKeepsIt() async throws {
        let (session, _) = await restored([failure("/user/email", status: 400), reply("/user/email", "{}")])
        await #expect(throws: ClientError.self) { try await session.updateEmail("next@example.test", oldCode: "123456", newCode: "654321") }
        #expect(session.phase == .signedIn)
        try await session.updateEmail("next@example.test", oldCode: "123456", newCode: "654321")
        #expect(session.phase == .signedOut); #expect(session.profile == nil); #expect(session.catalog == nil)
    }
    @Test func emailChangeSendsPasswordOnlyWhenProvided() async throws {
        let (session, transport) = await restored([failure("/user/email", status: 200), reply("/user/email", "{}")])
        await #expect(throws: ClientError.self) { try await session.updateEmail("next@example.test", oldCode: "", newCode: "", password: "Current-Test-Password") }
        #expect(session.phase == .signedIn)
        try await session.updateEmail("next@example.test", oldCode: "123456", newCode: "654321")
        let requests = await transport.recorded()
        let bodies = try [3, 4].map { try JSONDecoder().decode([String: String].self, from: #require(requests[$0].httpBody)) }
        #expect(bodies == [["newemail": "next@example.test", "old_emailcode": "", "new_emailcode": "", "passwd": "Current-Test-Password"],
                           ["newemail": "next@example.test", "old_emailcode": "123456", "new_emailcode": "654321"]])
        #expect(session.phase == .signedOut)
    }
    @Test func twoFactorCheckFailureNeverEnablesFactor() async throws {
        let (session, transport) = await restored([failure("/user/ga-set", status: 200)])
        await #expect(throws: ClientError.self) { try await session.enableTwoFactor(code: "123456", password: "Current-Test-Password") }
        #expect(await transport.recorded().count == 4)
    }
    @Test func twoFactorEnableChecksPossessionFirst() async throws {
        let (session, transport) = await restored([reply("/user/ga-set", "{}")])
        _ = try await session.enableTwoFactor(code: "123456", password: "Current-Test-Password")
        let requests = await transport.recorded()
        let body = try #require(JSONSerialization.jsonObject(with: requests.last!.httpBody!) as? [String: String])
        #expect(body == ["enable": "1", "code": "123456", "passwd": "Current-Test-Password"])
    }
    @Test func sensitiveFactorChangesSubmitPasswordAndRejectEmptyOnes() async throws {
        let (session, transport) = await restored([
            reply("/user/ga-reset", #"{"ga_token":"SYNTHETICSECRET","ga_url":"otpauth://synthetic"}"#),
            .init(path: "/user/telegram-reset", result: .success(HTTPResult(data: Data(#"{"ret":1,"msg":"","data":{"bind_token":"synthetic-bind"}}"#.utf8), status: 200)))
        ])
        await #expect(throws: ClientError.self) { try await session.enableTwoFactor(code: "123456", password: "") }
        await #expect(throws: ClientError.self) { try await session.resetTwoFactor(password: "") }
        await #expect(throws: ClientError.self) { try await session.resetTelegram(password: "") }
        #expect(await transport.recorded().count == 3)
        #expect(try await session.resetTwoFactor(password: "Current-Test-Password").gaToken == "SYNTHETICSECRET")
        let telegram = try await session.resetTelegram(password: "Current-Test-Password")
        #expect(telegram.binding.bindToken == "synthetic-bind" && !telegram.binding.bound)
        let requests = await transport.recorded()
        let bodies = try requests.suffix(2).map { try JSONDecoder().decode([String: String].self, from: #require($0.httpBody)) }
        #expect(bodies == [["passwd": "Current-Test-Password"], ["passwd": "Current-Test-Password"]])
    }
    @Test func editOptionsDecodeWithoutBindToken() async throws {
        let (session, _) = await restored([reply("/user/edit-options", #"{"ga_enable":0,"ga_token":"","ga_url":"","enable_telegram":true,"telegram_unbind_kick":false,"telegram_bot":"synthetic_bot","im_value":"","bind_token":"","telegram_id":0,"mail_notify_settings":{},"mail_notify_preferences":{}}"#)])
        #expect(try await session.editOptions().telegramId == 0)
    }
    @Test func accountDeletionSendsOnlyTheRequiredProof() async throws {
        let (session, transport) = await restored([failure("/user/kill", status: 200), reply("/user/kill", "{}"), reply("/user/account-status", Fixture.status(-1))])
        await #expect(throws: ClientError.self) { try await session.deleteAccount(password: "Current-Test-Password") }
        #expect(session.phase == .signedIn)
        _ = try await session.deleteAccount(emailCode: "ABC123")
        let requests = await transport.recorded()
        let bodies = try [3, 4].map { try JSONDecoder().decode([String: String].self, from: #require(requests[$0].httpBody)) }
        #expect(bodies == [["passwd": "Current-Test-Password"], ["email_code": "ABC123"]])
        #expect(session.phase == .restricted)
    }
    @Test func failedEmailSendDoesNotStartCooldownAndSuccessDoes() async throws {
        let (session, transport) = await restored([failure("/user/send-old-email-verify", status: 400), reply("/user/send-old-email-verify", "{}")])
        await #expect(throws: ClientError.self) { try await session.sendAccountEmail(.oldEmail) }
        #expect(session.accountEmailCooldown(.oldEmail) == 0)
        _ = try await session.sendAccountEmail(.oldEmail)
        #expect(session.accountEmailCooldown(.oldEmail) > 0)
        await #expect(throws: ClientError.self) { try await session.sendAccountEmail(.oldEmail) }
        #expect(await transport.recorded().count == 5)
    }
    @Test func noAutomaticRetryForWriteAfterNetworkFailure() async throws {
        let (session, transport) = await restored([.init(path: "/tickets/1/close", result: .failure(.networkFailure(URLError.networkConnectionLost.rawValue)))])
        await #expect(throws: ClientError.self) { try await session.closeTicket(1) }
        #expect(await transport.recorded().count == 4)
    }
    @Test func inviteResetUsesPUT() async throws {
        let (session, transport) = await restored([reply("/user/invite", "{}")])
        _ = try await session.resetInvite()
        #expect(await transport.recorded().last?.httpMethod == "PUT")
    }
    @Test func inviteRecordListsKeepSeparateSearches() async throws {
        let (session, transport) = await restored([reply("/user/invite", "{}")])
        _ = try? await session.invite(invitedPage: 1, invitedSearch: "a", paybackPage: 2, paybackSearch: "b")
        let url = try #require(await transport.recorded().last?.url)
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(items["invited_search"] == "a" && items["payback_search"] == "b")
        #expect(items["payback_page"] == "2" && items["withdraw_page"] == nil)
    }
    @Test func malformedPaginationIsRejected() async throws {
        let (session, _) = await restored([reply("/tickets", #"{"tickets":[],"banned":false,"enable_ticket":true,"current_page":0,"last_page":0,"total":-1,"per_page":10}"#)])
        await #expect(throws: ClientError.self) { try await session.tickets(page: 1, search: "") }
    }
    @Test func additionalVerificationCodesAreRedacted() async throws {
        let transport = FakeTransport([.init(path: "/user/email", result: .success(HTTPResult(data: Data(#"{"ret":0,"msg":"123456 654321 synthetic-token"}"#.utf8), status: 400)))])
        let api = PanelAPI(device: Fixture.device, transport: transport)
        do {
            _ = try await api.perform("/user/email", origin: Fixture.endpoints.site, token: "synthetic-token", body: ["old_emailcode": "123456", "new_emailcode": "654321"])
            Issue.record("应拒绝失败响应")
        } catch let error as ClientError {
            #expect(!error.localizedDescription.contains("123456")); #expect(!error.localizedDescription.contains("654321")); #expect(!error.localizedDescription.contains("synthetic-token"))
        }
    }
}

@Suite("业务响应解析", .isolatedUserData)
struct BusinessModelTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: Data(json.utf8))
    }
    @Test func emptyPHPMapsAndMalformedMaps() throws {
        let prefix = #""total_upload":"0B","total_download":"0B","total_usage":"0B","total_rate_info":"无","log_keep_days":30"#
        let empty = try decode(TrafficHistory.self, "{\(prefix),\"traffic\":[],\"node_traffic\":[]}")
        #expect(empty.traffic.isEmpty && empty.nodeTraffic.isEmpty)
        #expect(throws: (any Error).self) { try decode(TrafficHistory.self, "{\(prefix),\"traffic\":[1],\"node_traffic\":[]}") }
    }
    @Test func externalLinksRejectUnsafeValues() {
        for text in ["javascript:alert(1)", "file:///etc/passwd", "https://user:secret@example.test", "https://example.test\n/", "https:"] { #expect(ClientLink.external(text) == nil) }
        #expect(ClientLink.external("weixin://wxpay/synthetic") == nil)
    }
    @Test func subscriptionDraftEncodingPreservesMihomoFieldsAndOmitsLocalID() throws {
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(CustomProxyGroup(name: "synthetic", includeNodes: true, proxies: ["DIRECT"]))
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["id"] == nil); #expect(body["include_nodes"] as? Bool == true); #expect(body["proxies"] as? [String] == ["DIRECT"])
    }
}

extension BusinessSessionTests {
    @Test func directAttachmentOnlyReceivesScopedUploadToken() async throws {
        let grant = #"{"direct":1,"upload_url":"https://files.example.test/api/client/v1/upload","token":"scoped-upload-token","url":"https://files.example.test/file.jpg","originalName":"file.jpg","kind":"image"}"#
        let (session, transport) = await restored([reply("/tickets/upload", grant), reply("/upload", "{}")])
        let attachment = try await session.uploadTicketAttachment(data: Data([1, 2, 3]), name: "file.jpg")
        #expect(attachment.url == "https://files.example.test/file.jpg")
        let upload = try #require(await transport.recorded().last)
        #expect(upload.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(upload.value(forHTTPHeaderField: "X-Files-Token") == "scoped-upload-token")
        #expect(upload.value(forHTTPHeaderField: "X-Device-Name") == nil)
        #expect(upload.httpBody == Data([1, 2, 3]) && upload.httpMethod == "POST")
    }
    @Test func directAttachmentRejectsInsecureURLBeforeSendingToken() async throws {
        let grant = #"{"direct":1,"upload_url":"http://files.example.test/api/client/v1/upload","token":"scoped-upload-token","url":"https://files.example.test/file.jpg","originalName":"file.jpg","kind":"image"}"#
        let (session, transport) = await restored([reply("/tickets/upload", grant)])
        await #expect(throws: ClientError.self) { try await session.uploadTicketAttachment(data: Data([1]), name: "file.jpg") }
        #expect(await transport.recorded().count == 4)
    }
    @Test func multipartUploadUsesAuthenticatedPanelAndEscapesFilename() async throws {
        let (session, transport) = await restored([reply("/tickets/upload", #"{"direct":0}"#), reply("/tickets/upload", #"{"url":"/upload/file.txt","originalName":"file.txt","kind":"file"}"#)])
        let result = try await session.uploadTicketAttachment(data: Data("synthetic-content".utf8), name: "quote\".txt")
        #expect(result.url == "https://site.example.test/upload/file.txt")
        let request = try #require(await transport.recorded().last)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token")
        #expect(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data;") == true)
        let body = String(decoding: request.httpBody!, as: UTF8.self)
        #expect(body.contains("filename=\"quote_.txt\"") && body.contains("synthetic-content"))
    }
    @Test func lateAttachmentResultAfterLogoutIsDiscarded() async throws {
        let (session, transport) = await restored([reply("/tickets/upload", #"{"direct":0}"#), reply("/tickets/upload", #"{"url":"/upload/file.txt","originalName":"file.txt","kind":"file"}"#, paused: true), reply("/auth/logout", "{}")])
        let work = Task { try await session.uploadTicketAttachment(data: Data([1]), name: "file.txt") }
        await transport.waitUntilPaused(); await session.logout(); await transport.resume()
        await #expect(throws: CancellationError.self) { try await work.value }
    }
    @Test func profileReportsConnectionOnlyWhenActuallyConnected() async throws {
        let transport = FakeTransport([reply("/user/profile", Fixture.profile), reply("/user/profile", Fixture.profile)])
        let api = PanelAPI(device: Fixture.device, transport: transport)
        _ = try await api.profile(Fixture.endpoints, token: "synthetic-token", connected: false)
        _ = try await api.profile(Fixture.endpoints, token: "synthetic-token", connected: true)
        let requests = await transport.recorded()
        #expect(requests[0].value(forHTTPHeaderField: "X-ECY-Connected") == nil)
        #expect(requests[1].value(forHTTPHeaderField: "X-ECY-Connected") == "1")
        #expect(requests[1].value(forHTTPHeaderField: "X-ECY-Node-Used") == "1")
    }
    @Test func deviceNoticeStopsExistingConnectionWithoutAutomaticAcknowledgement() async {
        let kicked = Fixture.profile.replacingOccurrences(of: #""online_client_count":1"#, with: #""online_client_count":3,"online_client_self":false,"device_kick_notice":true,"device_kick_reason":"remove""#)
        let transport = FakeTransport([reply("/user/account-status", Fixture.status()), reply("/user/profile", Fixture.profile), reply("/config/clash", Fixture.catalog), reply("/user/account-status", Fixture.status()), reply("/user/profile", kicked)])
        let vault = MemoryVault(); vault.value = Fixture.stored
        let driver = RecordingTunnelDriver()
        let tracked = ConnectionController(driver: driver)
        let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport), vault: vault, connection: tracked)
        await session.start(); driver.statusChanged?(.connected)
        let previous = driver.stopCount
        await session.refresh()
        #expect(tracked.state == .disconnected && driver.stopCount > previous)
        #expect(session.profile?.deviceKickNotice == true && session.needsDeviceSlot)
        #expect(await transport.recorded().count == 5)
    }
    @Test func failedCheckinCannotChangeQuota() async throws {
        let increased = Fixture.profile.replacingOccurrences(of: #""transfer_enable":1000"#, with: #""transfer_enable":2048"#)
        let (session, _) = await restored([failure("/user/checkin", status: 400), reply("/user/checkin", increased)])
        await #expect(throws: ClientError.self) { try await session.checkin() }
        #expect(session.profile?.transferEnable == 1000)
        _ = try await session.checkin()
        #expect(session.profile?.transferEnable == 2048)
    }
}
extension BusinessModelTests {
    @Test func attachmentLimitsAndHTMLCannotIntroduceActiveMarkup() throws {
        for name in ["../file.txt", "file\n.txt", "file.exe", "file\\name.txt"] {
            #expect(throws: ClientError.self) { try TicketUpload.validate(name: name, size: 1) }
        }
        #expect(throws: ClientError.self) { try TicketUpload.validate(name: "file.zip", size: TicketUpload.maximumBytes + 1) }
        let content = try TicketContent.html("", attachments: [.init(url: "https://files.example.test/a?x=1&y=2", originalName: "<script>.txt", kind: "file")])
        #expect(!content.contains("<script>") && content.contains("&amp;y=2"))
        #expect(throws: ClientError.self) { try TicketContent.html("", attachments: [.init(url: "javascript:alert(1)", originalName: "x", kind: "file")]) }
        #expect(throws: ClientError.self) { try TicketContent.html(String(repeating: "字", count: 1000), attachments: [.init(url: "https://example.test/file.txt", originalName: "file.txt", kind: "file")]) }
    }
    @Test func ticketAttachmentsUseMediaTagsByKind() throws {
        let content = try TicketContent.html("a\nb", attachments: [
            .init(url: "https://files.example.test/p.png", originalName: "p\".png", kind: "image"),
            .init(url: "https://files.example.test/v.mp4", originalName: "v.mp4", kind: "video"),
            .init(url: "https://files.example.test/l.log", originalName: "l.log", kind: "file")])
        #expect(content == #"a<br>b<p><img src="https://files.example.test/p.png" alt="p&quot;.png"></p><p><video src="https://files.example.test/v.mp4" controls></video></p><p><a href="https://files.example.test/l.log">l.log</a></p>"#)
    }
    // 各组节点文件只带成员名单时目录按面板下发的形态保留，装配时才按 ecy-panel-nodes 还原成完整节点
    @Test func nodeMemberListsAssembleIntoFullProviderPayloads() throws {
        let group = "ecy-panel-" + String(repeating: "a", count: 64)
        func envelope(_ provider: String) -> Data {
            Data(#"{"ret":1,"data":{"revision":"r","node_labels":{},"config":{"proxies":[],"proxy-providers":{"ecy-panel-nodes":{"type":"file","path":"ecy-panel-nodes.json","payload":[{"name":"node-1","type":"vless","port":443},{"name":"node-2","type":"vless","port":8443}]},"\#(group)":\#(provider)},"proxy-groups":[{"name":"g","type":"select","use":["\#(group)"]}],"rules":["MATCH,g"]}}}"#.utf8)
        }
        func assembled(_ data: Data) throws -> NSDictionary {
            let catalog = try NodeCatalog(response: data)
            #expect(catalog.groups.first?.members == ["node-2", "node-1"])
            let config = try JSONSerialization.jsonObject(with: catalog.assemble(options: .packetFlow).data) as! [String: Any]
            return (config["proxy-providers"] as! [String: Any])[group] as! NSDictionary
        }
        let full = envelope(#"{"type":"file","path":"\#(group).json","payload":[{"name":"node-2","type":"vless","port":8443},{"name":"node-1","type":"vless","port":443}]}"#)
        let compact = envelope(#"{"type":"file","path":"\#(group).json","members":["node-2","node-1"]}"#)
        #expect(try assembled(compact) == assembled(full))
        #expect(try assembled(compact)["members"] == nil)
        for invalid in [#"{"type":"file","path":"\#(group).json","members":["node-9"]}"#, #"{"type":"file","path":"\#(group).json","members":[]}"#,
                        #"{"type":"file","path":"\#(group).json","members":["node-1"],"payload":[{"name":"node-1","type":"vless"}]}"#] {
            #expect(throws: ProfileValidationError.self) { try NodeCatalog(response: envelope(invalid)).validate() }
        }
    }
    @Test func ticketMessageNameFallsBackWhenMissing() throws {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let messages = try decoder.decode([TicketDetail.Message].self, from: Data(#"[{"id":1,"is_admin":true,"user_name":" ","content":"","datetime":""},{"id":2,"is_admin":false,"content":"","datetime":""}]"#.utf8))
        #expect(messages.map(\.userName) == [L10n.t("管理员"), L10n.t("我")])
    }
    @MainActor @Test func announcementBrowserAlwaysOpensNewest() {
        let suite = "announcement-open-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!; defer { defaults.removePersistentDomain(forName: suite) }
        let state = AnnouncementState(defaults: defaults)
        state.configure(site: URL(string: "https://site.example.test"), userID: 7)
        let items = [Announcement(id: 1, title: "", date: "2026-03-01", updatedAt: "2026-03-01 00:00:00", content: ""),
                     Announcement(id: 3, title: "", date: "2026-02-01", updatedAt: "2026-02-01T08:00:00Z", content: ""),
                     Announcement(id: 2, title: "", date: "2026-01-01", updatedAt: "2026-11-01 08:00:00", content: "")]
        state.accept(AnnouncementBundle(announcements: items, popup: nil))
        #expect(state.openIndex(items) == 1)
        state.markSeen(items[1])
        #expect(state.hasUnread)
        #expect(state.openIndex(items) == 1)
        state.markAllSeen()
        #expect(state.openIndex(items) == 1)
        #expect(state.openIndex([items[0]]) == 0)
    }
    @Test func richMediaBecomesSafeLinksWithoutLoadingResources() throws {
        let html = #"<img src='/image.jpg' alt='图片'><video><source src='https://files.example.test/movie.mp4'></video><img src='javascript:alert(1)'><a href='file:///secret'>禁止本地链接</a>"#
        let document = try RichDocument(html: html, origin: URL(string: "https://site.example.test")!)
        #expect(document.runs.compactMap(\.link).map(\.absoluteString) == ["https://site.example.test/image.jpg", "https://files.example.test/movie.mp4"])
    }
}

@MainActor @Suite struct AnnouncementTests {
    private func bundle(_ revision: String = "2026-01-01", popup: Int = 2) throws -> AnnouncementBundle {
        let data = Data("""
        {"announcements":[{"id":1,"title":"固定公告","date":"","updated_at":"fixed","content":""},{"id":2,"title":"新公告","date":"2026-01-01","updated_at":"\(revision)","content":"正文"}],"popup":{"id":\(popup),"title":"公告","date":"","updated_at":"\(revision)","content":"正文"}}
        """.utf8)
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(AnnouncementBundle.self, from: data)
    }
    @Test func revisionChangesBecomeUnreadAndFixedNoticeDoesNot() throws {
        let suite = "ECYCloudTests.announcements.\(UUID())", site = Fixture.endpoints.site
        let defaults = UserDefaults(suiteName: suite)!; defer { defaults.removePersistentDomain(forName: suite) }
        let state = AnnouncementState(defaults: defaults)
        state.configure(site: site, userID: 7); state.accept(try bundle())
        #expect(state.hasUnread)
        state.markSeen(try bundle().announcements[1]); #expect(!state.hasUnread)
        state.accept(try bundle("2026-01-02")); #expect(state.hasUnread)
        state.markAllSeen(); #expect(!state.hasUnread)
        let restored = AnnouncementState(defaults: defaults)
        restored.configure(site: site, userID: 7); restored.accept(try bundle("2026-01-02"))
        #expect(!restored.hasUnread)
    }
    @Test func popupOnlyAcknowledgementPersistsAndChangesShowAgain() throws {
        let suite = "ECYCloudTests.announcements.\(UUID())", site = Fixture.endpoints.site
        let defaults = UserDefaults(suiteName: suite)!; defer { defaults.removePersistentDomain(forName: suite) }
        let state = AnnouncementState(defaults: defaults)
        state.configure(site: site, userID: 7); state.accept(try bundle())
        #expect(state.takePopup() != nil); #expect(state.takePopup() == nil)
        state.configure(site: nil, userID: nil); state.configure(site: site, userID: 7); state.accept(try bundle())
        let popup = try #require(state.takePopup()); state.dismissPopup(popup)
        state.configure(site: nil, userID: nil); state.configure(site: site, userID: 7); state.accept(try bundle())
        #expect(state.takePopup() == nil)
        state.accept(try bundle("2026-01-02")); #expect(state.takePopup() != nil)
    }
    @Test func accountAndSiteChangesCannotReuseAnotherAccountsState() throws {
        let suite = "ECYCloudTests.announcements.\(UUID())", site = Fixture.endpoints.site
        let defaults = UserDefaults(suiteName: suite)!; defer { defaults.removePersistentDomain(forName: suite) }
        let state = AnnouncementState(defaults: defaults)
        state.configure(site: site, userID: 7); state.accept(try bundle()); state.markAllSeen()
        state.configure(site: site, userID: 8)
        #expect(state.bundle == nil && state.seen.isEmpty)
        state.accept(try bundle()); #expect(state.hasUnread)
        state.configure(site: URL(string: "https://other.example.test"), userID: 7)
        state.accept(try bundle()); #expect(state.hasUnread)
        state.configure(site: nil, userID: nil); state.accept(try bundle())
        #expect(state.bundle == nil && state.seen.isEmpty && state.takePopup() == nil)
    }
}

extension BusinessSessionTests {
    @Test func announcementResponseAfterLogoutCannotRestoreContent() async throws {
        let announcement = #"{"announcements":[{"id":2,"title":"旧账户公告","date":"","updated_at":"revision","content":"旧账户正文"}],"popup":null}"#
        let (session, transport) = await restored([reply("/announcements", announcement, paused: true), reply("/auth/logout", "{}")])
        let request = Task { try await session.announcements() }
        await transport.waitUntilPaused()
        await session.logout()
        await transport.resume()
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(session.announcementState.bundle == nil && session.phase == .signedOut)
    }
}

private actor ReleaseTransport: HTTPTransport {
    let status: Int, site: (status: Int, body: String)
    private(set) var urls: [String] = []
    init(status: Int, site: (status: Int, body: String) = (503, #"{"ret":0,"msg":"unavailable"}"#)) {
        self.status = status
        self.site = site
    }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        urls.append(request.url!.absoluteString)
        guard request.url?.host == "api.github.com" else { return HTTPResult(data: Data(site.body.utf8), status: site.status) }
        let entry = #"{"tag_name":"v999.0.0","published_at":"2026-01-01T00:00:00Z","draft":false,"prerelease":false}"#
        return HTTPResult(data: Data((request.url!.path.hasSuffix("/latest") ? entry : "[\(entry)]").utf8), status: status)
    }
}

@Suite("客户端更新检查时间", .timeLimit(.minutes(1)), .isolatedUserData)
@MainActor
struct ClientUpdateScheduleTests {
    @Test func successfulCheckIsPersistedAndGatesTheNextOne() async throws {
        let suite = "ecycloud-update-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var clock = Date(timeIntervalSince1970: 2_000_000_000)
        func session(_ status: Int) -> ClientSession {
            ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: ReleaseTransport(status: status)),
                          vault: MemoryVault(), preferences: ClientPreferences(defaults: defaults), now: { clock })
        }
        let limited = session(403)
        #expect(limited.untilUpdateCheck == 0)
        await #expect(throws: ClientError.self) { try await limited.checkClientUpdate() }
        #expect(limited.untilUpdateCheck == 0)
        let checked = session(200)
        #expect(try await checked.checkClientUpdate().latest == "999.0.0")
        #expect(checked.untilUpdateCheck == ClientSession.updateCheckInterval)
        clock += 3000
        #expect(session(200).untilUpdateCheck == 600)
        clock += 600
        #expect(session(200).untilUpdateCheck == 0)
        clock -= 7200
        #expect(session(200).untilUpdateCheck == 0)
    }

    @Test func siteReleaseCacheIsPreferredOverGitHub() async throws {
        let suite = "ecycloud-update-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let site = "https://site.example.test/api/client/v1/releases/"
        let github = "https://api.github.com/repos/"
        let cached = #"{"ret":1,"data":[{"tag_name":"v998.0.0","published_at":"2026-11-16T00:00:00Z","prerelease":false,"assets":[]}]}"#
        let cases: [((Int, String), String, [String])] = [
            ((200, cached), "998.0.0", [site + "client", site + "kernel"]),
            ((503, #"{"ret":0,"msg":"unavailable"}"#), "999.0.0",
             [site + "client", github + "ECYCloud/ECYCloudClient/releases?per_page=30", site + "kernel", github + "MetaCubeX/mihomo/releases/latest"]),
            ((200, #"{"ret":1,"data":[]}"#), "999.0.0",
             [site + "client", github + "ECYCloud/ECYCloudClient/releases?per_page=30", site + "kernel", github + "MetaCubeX/mihomo/releases/latest"]),
        ]
        for (reply, latest, urls) in cases {
            let transport = ReleaseTransport(status: 200, site: reply)
            let session = ClientSession(endpoints: Fixture.endpoints, api: PanelAPI(device: Fixture.device, transport: transport),
                                        vault: MemoryVault(), preferences: ClientPreferences(defaults: defaults))
            #expect(try await session.checkClientUpdate().latest == latest)
            #expect(try await session.latestKernelVersion() == latest)
            #expect(await transport.urls == urls)
        }
    }
}