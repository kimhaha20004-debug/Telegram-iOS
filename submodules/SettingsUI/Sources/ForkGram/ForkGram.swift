import Foundation
import UIKit
import Security

// Copy into submodules/SettingsUI/Sources/ForkGram/ForkGram.swift.
// This module never modifies Telegram's Peer, Stars, TON or Message models.
struct FGProfile: Codable {
    var alias = ""
    var demo_stars: Int64 = 0
    var demo_ton_nano: Int64 = 0
    var decorative_number = ""
    var badge = "none"
    var level = 0
    var showcase = ""
    var theme = "blue"
    var `public` = false
    var allow_gifts = false
    var allow_style_copy = false
}
struct FGEnvelope: Codable { let user_id: String; let revision: Int64; var data: FGProfile }
struct FGGift: Codable { let id: String; let sender_id: String; let recipient_id: String; let template: String; let created_at: String; let virtual: Bool }
struct FGSnapshot: Codable { let type: String; let profile: FGEnvelope; let gifts: [FGGift] }
struct FGChallenge: Codable { let code: String; let proof: String; let bot_url: URL }
struct FGSession: Codable { let token: String; let user_id: String }
struct FGUpdate: Encodable { let revision: Int64; let data: FGProfile }
struct FGSend: Encodable { let recipient_id: String; let template: String; let request_id: UUID }
struct FGCopy: Encodable { let source_id: String; let revision: Int64 }
struct FGReceipt: Decodable { let id: String; let virtual: Bool }
struct FGError: LocalizedError { let status: Int; var errorDescription: String? { "ForkGram: HTTP \(status)" } }

final class FGAPI {
    let base: URL
    let userID: String
    private let session = URLSession(configuration: .ephemeral)
    init(base: URL, userID: String) { self.base = base; self.userID = userID }
    private var key: [String: Any] { [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"ForkGram.\(base.host ?? "")",kSecAttrAccount as String:userID] }
    var token: String? {
        var q = key; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?; guard SecItemCopyMatching(q as CFDictionary,&result) == errSecSuccess, let d = result as? Data else { return nil }; return String(data:d,encoding:.utf8)
    }
    func save(_ value: String) throws {
        SecItemDelete(key as CFDictionary); var q=key; q[kSecValueData as String]=Data(value.utf8); q[kSecAttrAccessible as String]=kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(q as CFDictionary,nil)==errSecSuccess else { throw FGError(status: -1) }
    }
    func clear() { SecItemDelete(key as CFDictionary) }
    private func request(_ path: String, method: String, body: Data?, auth: Bool) throws -> URLRequest {
        guard base.scheme == "https" else { throw FGError(status: -2) }
        var r=URLRequest(url:base.appendingPathComponent("api/v1/"+path)); r.httpMethod=method; r.httpBody=body; r.timeoutInterval=20
        if body != nil { r.setValue("application/json",forHTTPHeaderField:"Content-Type") }
        if auth { guard let token=token else { throw FGError(status:401) }; r.setValue("Bearer "+token,forHTTPHeaderField:"Authorization") }; return r
    }
    func call<T: Decodable>(_ path: String, method: String="GET", body: Data?=nil, auth: Bool=true) async throws -> T {
        let (data,response)=try await session.data(for:request(path,method:method,body:body,auth:auth)); let status=(response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw FGError(status:status) }; return try JSONDecoder().decode(T.self,from:data)
    }
    func challenge() async throws -> FGChallenge { try await call("auth/challenge",method:"POST",body:JSONEncoder().encode(["user_id":userID]),auth:false) }
    func exchange(_ c: FGChallenge) async throws { let r:FGSession=try await call("auth/exchange",method:"POST",body:JSONEncoder().encode(["code":c.code,"proof":c.proof]),auth:false); guard r.user_id==userID else { throw FGError(status:403) }; try save(r.token) }
    func me() async throws -> FGEnvelope { try await call("me/profile") }
    func profile(_ id: String) async throws -> FGEnvelope { guard id.allSatisfy({ $0.isASCII && $0.isNumber }), !id.isEmpty else { throw FGError(status:400) }; return try await call("profiles/"+id) }
    func update(_ p: FGEnvelope) async throws -> FGEnvelope { try await call("me/profile",method:"PUT",body:JSONEncoder().encode(FGUpdate(revision:p.revision,data:p.data))) }
    func gifts() async throws -> [FGGift] { try await call("me/gifts") }
    func send(_ id:String, template:String, requestID:UUID) async throws -> FGReceipt { try await call("gifts/send",method:"POST",body:JSONEncoder().encode(FGSend(recipient_id:id,template:template,request_id:requestID))) }
    func copyStyle(_ id:String, revision:Int64) async throws -> FGEnvelope { try await call("me/copy-style",method:"POST",body:JSONEncoder().encode(FGCopy(source_id:id,revision:revision))) }
    func socket() throws -> URLSessionWebSocketTask {
        let r=try request("ws",method:"GET",body:nil,auth:true); guard let url=r.url,var parts=URLComponents(url:url,resolvingAgainstBaseURL:false) else { throw FGError(status:400) }; parts.scheme="wss"; guard let wsURL=parts.url else { throw FGError(status:400) }; var ws=r; ws.url=wsURL; let task=session.webSocketTask(with:ws); task.resume(); return task
    }
}

@MainActor final class FGGlass: UIVisualEffectView {
    init() {
        // Native Liquid Glass requires Xcode 26 SDK. Material fallback for older OS.
        if #available(iOS 26.0, *) { super.init(effect: UIGlassEffect()) }
        else { super.init(effect: UIBlurEffect(style:.systemMaterial)) }
        layer.cornerRadius=24; clipsToBounds=true; layer.borderWidth=0.5; layer.borderColor=UIColor.white.withAlphaComponent(0.25).cgColor
        if UIAccessibility.isReduceTransparencyEnabled { effect=nil; backgroundColor = .secondarySystemGroupedBackground }
    }
    required init?(coder:NSCoder) { fatalError("init(coder:) is not supported") }
}

@MainActor final class FGSettings: UIViewController {
    let api: FGAPI
    private let stack=UIStackView()
    private var profile:FGEnvelope?
    private var challenge:FGChallenge?
    private var stream:Task<Void,Never>?
    private var socket:URLSessionWebSocketTask?
    private var fields:[String:UITextField]=[:]
    private var switches:[String:UISwitch]=[:]
    private let status=UILabel()
    private let giftsLabel=UILabel()
    private var pendingGift:FGSend?
    init(api:FGAPI) { self.api=api; super.init(nibName:nil,bundle:nil) }
    required init?(coder:NSCoder) { fatalError("init(coder:) is not supported") }
    override func viewDidLoad() {
        super.viewDidLoad(); title="ForkGram"; view.backgroundColor = .systemGroupedBackground
        navigationItem.rightBarButtonItem=UIBarButtonItem(barButtonSystemItem:.done,target:self,action:#selector(close))
        let scroll=UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints=false; view.addSubview(scroll)
        stack.axis = .vertical; stack.spacing=14; stack.translatesAutoresizingMaskIntoConstraints=false; scroll.addSubview(stack)
        NSLayoutConstraint.activate([scroll.topAnchor.constraint(equalTo:view.safeAreaLayoutGuide.topAnchor),scroll.bottomAnchor.constraint(equalTo:view.bottomAnchor),scroll.leadingAnchor.constraint(equalTo:view.leadingAnchor),scroll.trailingAnchor.constraint(equalTo:view.trailingAnchor),stack.topAnchor.constraint(equalTo:scroll.contentLayoutGuide.topAnchor,constant:16),stack.bottomAnchor.constraint(equalTo:scroll.contentLayoutGuide.bottomAnchor,constant:-24),stack.leadingAnchor.constraint(equalTo:scroll.contentLayoutGuide.leadingAnchor,constant:16),stack.trailingAnchor.constraint(equalTo:scroll.contentLayoutGuide.trailingAnchor,constant:-16),stack.widthAnchor.constraint(equalTo:scroll.frameLayoutGuide.widthAnchor,constant:-32)])
        status.numberOfLines=0; status.text="Декоративные данные ForkGram. Не являются данными или платежами Telegram."; stack.addArrangedSubview(status)
        let auth=card("Синхронизация"); button("Подтвердить аккаунт через бота",in:auth) { [weak self] in self?.begin() }; button("Завершить подтверждение",in:auth) { [weak self] in self?.finish() }; button("Загрузить профиль",in:auth) { [weak self] in self?.reload() }
        let balance=card("Демонстрационный баланс"); field("demo_stars","Демо Stars",in:balance,numeric:true); field("demo_ton_nano","Демо TON (нанотон)",in:balance,numeric:true)
        let appearance=card("Декоративный профиль · ForkGram"); field("alias","Псевдоним",in:appearance); field("decorative_number","Декоративный номер (+888)",in:appearance); field("badge","Бейдж: none / forkgram / amethyst",in:appearance); field("level","Уровень ForkGram",in:appearance,numeric:true); field("showcase","Канал-витрина (не привязка Telegram)",in:appearance); field("theme","Тема: blue / violet / mint",in:appearance)
        toggle("public","Показывать оформление другим",in:appearance); toggle("allow_gifts","Принимать виртуальные подарки",in:appearance); toggle("allow_style_copy","Разрешить копирование темы",in:appearance)
        button("Сохранить",in:appearance) { [weak self] in self?.save() }
        let giftCard=card("Виртуальные подарки · ForkGram"); field("recipient","ID получателя (пусто = себе)",in:giftCard,numeric:true); field("template","amethyst / flower / comet",in:giftCard); fields["template"]?.text="amethyst"; button("Отправить виртуальный подарок",in:giftCard) { [weak self] in self?.send() }; giftsLabel.numberOfLines=0; giftCard.addArrangedSubview(giftsLabel)
        let styles=card("Шаблоны"); field("source","ID автора темы",in:styles,numeric:true); button("Скопировать разрешённое оформление",in:styles) { [weak self] in self?.copyStyle() }
        if api.token != nil { reload(); connect() }
    }
    @objc private func close() { dismiss(animated:true) }
    override func viewDidDisappear(_ animated:Bool) { super.viewDidDisappear(animated); stream?.cancel(); socket?.cancel(with:.goingAway,reason:nil) }
    private func card(_ title:String)->UIStackView {
        let glass=FGGlass(); stack.addArrangedSubview(glass); let s=UIStackView(); s.axis = .vertical; s.spacing=12; s.translatesAutoresizingMaskIntoConstraints=false; glass.contentView.addSubview(s)
        NSLayoutConstraint.activate([s.topAnchor.constraint(equalTo:glass.contentView.topAnchor,constant:16),s.bottomAnchor.constraint(equalTo:glass.contentView.bottomAnchor,constant:-16),s.leadingAnchor.constraint(equalTo:glass.contentView.leadingAnchor,constant:16),s.trailingAnchor.constraint(equalTo:glass.contentView.trailingAnchor,constant:-16)])
        let l=UILabel(); l.font = .preferredFont(forTextStyle:.headline); l.numberOfLines=0; l.text=title; s.addArrangedSubview(l); return s
    }
    private func field(_ key:String,_ name:String,in s:UIStackView,numeric:Bool=false) { let label=UILabel(); label.text=name; label.font = .preferredFont(forTextStyle:.caption1); label.numberOfLines=0; s.addArrangedSubview(label); let f=UITextField(); f.borderStyle = .roundedRect; f.accessibilityLabel=name; f.autocapitalizationType = .none; if numeric { f.keyboardType = .numberPad }; s.addArrangedSubview(f); fields[key]=f }
    private func toggle(_ key:String,_ name:String,in s:UIStackView) { let row=UIStackView(); row.spacing=8; let l=UILabel(); l.text=name; l.numberOfLines=0; let t=UISwitch(); row.addArrangedSubview(l); row.addArrangedSubview(t); s.addArrangedSubview(row); switches[key]=t }
    private func button(_ title:String,in s:UIStackView,action:@escaping ()->Void) { let b=UIButton(type:.system); var c=UIButton.Configuration.tinted(); c.title=title; c.cornerStyle = .large; b.configuration=c; b.addAction(UIAction{_ in action()},for:.touchUpInside); s.addArrangedSubview(b) }
    private func run(_ operation:@escaping () async throws -> Void) { Task { do { try await operation() } catch { status.text=error.localizedDescription } } }
    private func begin() { run { let c=try await self.api.challenge(); self.challenge=c; UIApplication.shared.open(c.bot_url); self.status.text="Нажмите Start в боте и вернитесь в ForkGram." } }
    private func finish() { run { guard let c=self.challenge else { throw FGError(status:400) }; try await self.api.exchange(c); self.challenge=nil; self.reload(); self.connect() } }
    private func reload() { run { self.render(try await self.api.me()); self.showGifts(try await self.api.gifts()); self.status.text="Синхронизация выполнена." } }
    private func render(_ p:FGEnvelope) { profile=p; let d=p.data; let vals=["alias":d.alias,"demo_stars":String(d.demo_stars),"demo_ton_nano":String(d.demo_ton_nano),"decorative_number":d.decorative_number,"badge":d.badge,"level":String(d.level),"showcase":d.showcase,"theme":d.theme]; for (k,v) in vals { fields[k]?.text=v }; switches["public"]?.isOn=d.public; switches["allow_gifts"]?.isOn=d.allow_gifts; switches["allow_style_copy"]?.isOn=d.allow_style_copy }
    private func save() { run { guard var p=self.profile else { throw FGError(status:409) }; func value(_ k:String)->String { self.fields[k]?.text ?? "" }; guard let stars=Int64(value("demo_stars")),let ton=Int64(value("demo_ton_nano")),let level=Int(value("level")) else { throw FGError(status:400) }; p.data=FGProfile(alias:value("alias"),demo_stars:stars,demo_ton_nano:ton,decorative_number:value("decorative_number"),badge:value("badge"),level:level,showcase:value("showcase"),theme:value("theme"),public:self.switches["public"]?.isOn ?? false,allow_gifts:self.switches["allow_gifts"]?.isOn ?? false,allow_style_copy:self.switches["allow_style_copy"]?.isOn ?? false); self.render(try await self.api.update(p)); self.status.text="Сохранено." } }
    private func showGifts(_ gifts:[FGGift]) { giftsLabel.text=gifts.filter{$0.recipient_id==api.userID}.map{"ForkGram · \($0.template) · от \($0.sender_id)"}.joined(separator:"\n") }
    private func send() { run { let raw=self.fields["recipient"]?.text ?? ""; let id=raw.isEmpty ? self.api.userID:raw; let template=self.fields["template"]?.text ?? "amethyst"; let pending=self.pendingGift; let request=(pending?.recipient_id==id && pending?.template==template) ? pending! : FGSend(recipient_id:id,template:template,request_id:UUID()); self.pendingGift=request; _=try await self.api.send(id,template:template,requestID:request.request_id); self.pendingGift=nil; self.showGifts(try await self.api.gifts()); self.status.text="Виртуальный подарок отправлен." } }
    private func copyStyle() { run { guard let p=self.profile else { throw FGError(status:409) }; self.render(try await self.api.copyStyle(self.fields["source"]?.text ?? "",revision:p.revision)); self.status.text="Тема скопирована." } }
    private func connect() { stream?.cancel(); socket?.cancel(with:.goingAway,reason:nil); stream=Task { [weak self] in guard let self=self else{return}; while !Task.isCancelled { do { let ws=try self.api.socket(); self.socket=ws; while !Task.isCancelled { let msg=try await ws.receive(); let data:Data; switch msg { case .data(let d):data=d; case .string(let s):data=Data(s.utf8); @unknown default:continue }; let snapshot=try JSONDecoder().decode(FGSnapshot.self,from:data); self.showGifts(snapshot.gifts); if self.profile == nil { self.render(snapshot.profile) } else if self.profile?.revision != snapshot.profile.revision { self.status.text="Профиль изменён на другом устройстве. Нажмите «Загрузить профиль»." } } } catch { if !Task.isCancelled { self.status.text="Связь прервана. Повторное подключение…" } }; try? await Task.sleep(nanoseconds:3_000_000_000) } } }
}

// Presentation adapters: attach as separate cards, not as Telegram facts.
@MainActor enum FGPresentation {
    static func profileCard(_ p:FGEnvelope)->UIView {
        let label=UILabel(); label.numberOfLines=0; label.font = .preferredFont(forTextStyle:.body)
        let d=p.data; label.text="ForkGram · декоративное оформление\nПсевдоним: \(d.alias)\nДекоративный номер: \(d.decorative_number)\nБейдж ForkGram: \(d.badge)\nУровень ForkGram: \(d.level)\nКанал-витрина: \(d.showcase)"; return label
    }
    static func balanceCard(_ p:FGEnvelope)->UIView { let l=UILabel(); l.numberOfLines=0; l.text="Демо-баланс ForkGram · без денежной стоимости\nStars: \(p.data.demo_stars)\nTON (нанотон): \(p.data.demo_ton_nano)"; return l }
    static func chatCard(_ gifts:[FGGift], me:String, peer:String)->UIView { let l=UILabel(); l.numberOfLines=0; l.text=gifts.filter{($0.sender_id==me && $0.recipient_id==peer)||($0.sender_id==peer && $0.recipient_id==me)}.map{"Виртуальный подарок ForkGram: \($0.template)"}.joined(separator:"\n"); return l }
    static func copyStyleAction(api:FGAPI,source:String,completion:@escaping (Result<FGEnvelope,Error>)->Void)->UIAction { UIAction(title:"Скопировать оформление ForkGram",image:UIImage(systemName:"square.on.square")){_ in Task { do { let p=try await api.me(); completion(.success(try await api.copyStyle(source,revision:p.revision))) } catch { completion(.failure(error)) } } } }
}

// Public entry for Telegram settings. Pass actual active account ID, never a peer ID.
@MainActor public func makeForkGramSettings(baseURL:URL, telegramUserID:String)->UIViewController {
    UINavigationController(rootViewController:FGSettings(api:FGAPI(base:baseURL,userID:telegramUserID)))
}

// Cross-module adapters for explicit insertion into Telegram UI containers.
@MainActor public enum ForkGramBridge {
    public static func profileCard(baseURL:URL, accountID:String, peerID:String) async throws -> UIView {
        let api=FGAPI(base:baseURL,userID:accountID); return FGPresentation.profileCard(try await api.profile(peerID))
    }
    public static func balanceCard(baseURL:URL, accountID:String) async throws -> UIView {
        let api=FGAPI(base:baseURL,userID:accountID); return FGPresentation.balanceCard(try await api.me())
    }
    public static func chatCard(baseURL:URL, accountID:String, peerID:String) async throws -> UIView {
        let api=FGAPI(base:baseURL,userID:accountID); return FGPresentation.chatCard(try await api.gifts(),me:accountID,peer:peerID)
    }
    public static func copyStyleAction(baseURL:URL, accountID:String, peerID:String, completion:@escaping (Error?)->Void) -> UIAction {
        FGPresentation.copyStyleAction(api:FGAPI(base:baseURL,userID:accountID),source:peerID) { result in
            switch result { case .success:completion(nil); case .failure(let error):completion(error) }
        }
    }
    public static func sendVirtualGift(baseURL:URL, accountID:String, peerID:String, template:String, requestID:UUID) async throws {
        _ = try await FGAPI(base:baseURL,userID:accountID).send(peerID,template:template,requestID:requestID)
    }
}
