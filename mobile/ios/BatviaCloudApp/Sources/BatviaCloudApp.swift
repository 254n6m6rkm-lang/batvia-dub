import SwiftUI
import PhotosUI
import CoreTransferable
import UniformTypeIdentifiers
import AVKit
@preconcurrency import AVFoundation
import Security

private let gold = Color(red: 0.88, green: 0.75, blue: 0.42)
private let canvas = Color(red: 0.055, green: 0.067, blue: 0.09)
private let panel = Color(red: 0.10, green: 0.12, blue: 0.16)

struct CloudFailure: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
struct CloudStatus: Decodable, Sendable {
    let ready: Bool
    let model_error: Bool
    let calls: Bool
    let busy: Bool
    let max_video_seconds: Int
}
struct DubJob: Decodable, Sendable {
    let id: String
    let state: String
    let progress: Int
    let message: String
    var terminal: Bool { ["done", "failed", "cancelled"].contains(state) }
}
struct PhoneCall: Decodable, Sendable {
    let id: String
    let state: String
    let message: String
    let reply: String
    let reply_id: Int
    let busy: Bool
}
private struct DialRequest: Encodable {
    let number: String
    let source: String
    let target: String
    let consent: Bool
}
private struct APIError: Decodable { let detail: String }
private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
struct CloudClient: Sendable {
    let base: URL
    let token: String
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 1200
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()
    init(endpoint: String, token: String) throws {
        guard let parts = URLComponents(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", parts.host != nil, parts.user == nil,
              parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let base = parts.url,
              token.count >= 32 else { throw CloudFailure("Geçerli HTTPS sunucu adresi ve erişim anahtarı gerekli.") }
        self.base = base; self.token = token
    }
    private func request(_ path: String, method: String = "GET", query: [URLQueryItem] = []) throws -> URLRequest {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw CloudFailure("Sunucu adresi geçersiz.") }
        parts.path = path
        parts.queryItems = query.isEmpty ? nil : query
        guard let url = parts.url else { throw CloudFailure("İstek oluşturulamadı.") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }
    private func validate(_ response: URLResponse, data: Data? = nil) throws {
        guard let http = response as? HTTPURLResponse else { throw CloudFailure("Sunucu yanıtı geçersiz.") }
        guard (200..<300).contains(http.statusCode) else {
            if let data, let error = try? JSONDecoder().decode(APIError.self, from: data) {
                throw CloudFailure(error.detail)
            }
            throw CloudFailure("Sunucu hatası (\(http.statusCode)).")
        }
    }
    private func json<T: Decodable & Sendable>(_ request: URLRequest, as: T.Type) async throws -> T {
        let (data, response) = try await Self.session.data(for: request)
        try validate(response, data: data)
        return try JSONDecoder().decode(T.self, from: data)
    }
    func status() async throws -> CloudStatus { try await json(request("/v1/status"), as: CloudStatus.self) }
    func submit(_ file: URL, source: String, target: String) async throws -> DubJob {
        try await VideoLimits.inspect(file, copying: false)
        let req = try request("/v1/dubs", method: "POST", query: [
            .init(name:"source",value:source), .init(name:"target",value:target), .init(name:"consent",value:"true")
        ])
        return try await upload(req, file: file, as: DubJob.self)
    }
    private func upload<T: Decodable & Sendable>(_ original: URLRequest, file: URL, as: T.Type) async throws -> T {
        var req = original
        req.setValue("application/octet-stream",forHTTPHeaderField:"Content-Type")
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        let (data,response) = try await Self.session.upload(for: req, fromFile: file)
        try validate(response,data:data)
        return try JSONDecoder().decode(T.self,from:data)
    }
    func job(_ id: String) async throws -> DubJob { try await json(request("/v1/dubs/\(id)"),as:DubJob.self) }
    func download(_ id: String) async throws -> URL {
        try VideoLimits.checkSpace(for: 200 * 1024 * 1024)
        let (temp,response) = try await Self.session.download(for: request("/v1/dubs/\(id)/result"))
        try validate(response)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BatviaOutput-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let file = dir.appendingPathComponent("Batvia-Dub.mp4")
        do { try FileManager.default.moveItem(at:temp,to:file) }
        catch { try? FileManager.default.removeItem(at:dir); throw error }
        return file
    }
    func cancel(_ id: String) async throws {
        let (data,response) = try await Self.session.data(for: request("/v1/dubs/\(id)",method:"DELETE"))
        try validate(response,data:data)
    }
    func dial(number: String, source: String, target: String) async throws -> PhoneCall {
        var req = try request("/v1/calls",method:"POST")
        req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        req.httpBody = try JSONEncoder().encode(DialRequest(number:number,source:source,target:target,consent:true))
        return try await json(req,as:PhoneCall.self)
    }
    func call(_ id:String) async throws -> PhoneCall { try await json(request("/v1/calls/\(id)"),as:PhoneCall.self) }
    func turn(_ id:String,file:URL) async throws -> PhoneCall {
        try await upload(request("/v1/calls/\(id)/turn",method:"POST"),file:file,as:PhoneCall.self)
    }
    func hangup(_ id:String) async throws {
        let (data,response) = try await Self.session.data(for:request("/v1/calls/\(id)",method:"DELETE"))
        try validate(response,data:data)
    }
}
private enum Vault {
    static let service = "com.batvia.dub.cloud"
    static func read() -> String {
        let query:[String:Any] = [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,
                                 kSecAttrAccount as String:"api",kSecReturnData as String:true,kSecMatchLimit as String:kSecMatchLimitOne]
        var result:CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary,&result)==errSecSuccess,let data=result as? Data else { return "" }
        return String(data:data,encoding:.utf8) ?? ""
    }
    static func save(_ value:String) throws {
        let query:[String:Any] = [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,kSecAttrAccount as String:"api"]
        if value.isEmpty { SecItemDelete(query as CFDictionary); return }
        let data=Data(value.utf8)
        let status=SecItemUpdate(query as CFDictionary,[kSecValueData as String:data] as CFDictionary)
        if status==errSecItemNotFound {
            var add=query; add[kSecValueData as String]=data
            add[kSecAttrAccessible as String]=kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(add as CFDictionary,nil)==errSecSuccess else { throw CloudFailure("Anahtar güvenli alana kaydedilemedi.") }
        } else if status != errSecSuccess { throw CloudFailure("Anahtar güncellenemedi.") }
    }
}
@MainActor final class CloudSettings: ObservableObject {
    @Published var endpoint=UserDefaults.standard.string(forKey:"batvia.cloud.endpoint") ?? ""
    @Published var token=Vault.read()
    @Published var status:CloudStatus?
    @Published var error=""
    @Published var checking=false
    var client:CloudClient? { try? CloudClient(endpoint:endpoint,token:token) }
    func save() async {
        guard let client else { error="Sunucu adresi ve anahtarı geçersiz."; return }
        checking=true; defer { checking=false }
        do {
            let status=try await client.status()
            try Vault.save(token)
            if UserDefaults.standard.string(forKey:"batvia.cloud.endpoint") != endpoint {
                UserDefaults.standard.removeObject(forKey:"batvia.cloud.activeJob")
            }
            UserDefaults.standard.set(endpoint,forKey:"batvia.cloud.endpoint")
            self.status=status; error=""
        } catch { status=nil; self.error=error.localizedDescription }
    }
    func refresh() async {
        guard let client else { status=nil; return }
        checking=true; defer { checking=false }
        do { status=try await client.status(); error="" }
        catch { status=nil; self.error=error.localizedDescription }
    }
}
struct GalleryMovie: Transferable, Sendable {
    let url:URL
    static var transferRepresentation:some TransferRepresentation {
        FileRepresentation(contentType:.movie) { item in SentTransferredFile(item.url) } importing: { received in
            try await VideoLimits.inspect(received.file, copying: true)
            let folder=FileManager.default.temporaryDirectory.appendingPathComponent("BatviaInput-\(UUID().uuidString)",isDirectory:true)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            let ext=received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let file=folder.appendingPathComponent("Video").appendingPathExtension(ext)
            do { try FileManager.default.copyItem(at:received.file,to:file) }
            catch { try? FileManager.default.removeItem(at:folder); throw error }
            return Self(url:file)
        }
    }
}
private struct Panel<Content:View>:View {
    @ViewBuilder let content:Content
    var body:some View {
        VStack(alignment:.leading,spacing:14) { content }
            .padding(18).frame(maxWidth:.infinity,alignment:.leading)
            .background(panel,in:RoundedRectangle(cornerRadius:20))
    }
}
private struct Action:View {
    let title:String
    var symbol="waveform"
    var disabled=false
    let action:()->Void
    var body:some View {
        Button(action:action) {
            Label(title,systemImage:symbol).font(.headline)
                .frame(maxWidth:.infinity,minHeight:52)
        }.buttonStyle(.borderedProminent).tint(gold).foregroundStyle(canvas)
            .disabled(disabled)
    }
}
private struct ServerState:View {
    @EnvironmentObject var settings:CloudSettings
    var body:some View {
        HStack {
            Circle().fill(settings.status?.ready == true ? Color.green : Color.orange).frame(width:8,height:8)
            Text(settings.status?.ready == true ? "Sunucu hazır" : settings.status?.model_error == true ? "Sunucu model hatası" : settings.status != nil ? "Modeller hazırlanıyor" : "Sunucu bağlı değil").font(.caption)
            Spacer()
            Button { Task { await settings.refresh() } } label: { Image(systemName:"arrow.clockwise") }
                .disabled(settings.checking)
        }.foregroundStyle(.secondary)
    }
}
private struct SettingsScreen:View {
    @EnvironmentObject var settings:CloudSettings
    @FocusState private var focus:Bool
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                Panel {
                    Text("Bulut bağlantısı").font(.title2.bold())
                    Text("Yapay zekâ modelleri telefonunuza indirilmez. Yalnızca kendi HTTPS sunucunuza bağlanın.").font(.subheadline).foregroundStyle(.secondary)
                    TextField("https://sunucu-adresi",text:$settings.endpoint)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().focused($focus)
                        .padding(12).background(canvas,in:RoundedRectangle(cornerRadius:12))
                    SecureField("Sunucu erişim anahtarı",text:$settings.token).textInputAutocapitalization(.never).autocorrectionDisabled().focused($focus)
                        .padding(12).background(canvas,in:RoundedRectangle(cornerRadius:12))
                    Action(title:"Kaydet ve bağlantıyı test et",symbol:"link",disabled:settings.checking) {
                        focus=false; Task { await settings.save() }
                    }
                    ServerState()
                    if !settings.error.isEmpty { Text(settings.error).foregroundStyle(.orange).font(.footnote) }
                }
                Panel {
                    Label("Gizlilik",systemImage:"lock.shield").font(.headline)
                    Text("Video ve ses, yalnızca açık onayınızla yapılandırdığınız sunucuya gönderilir. Sunucu geçici dosyaları işler; tamamlanan sonuçlar bir saat içinde silinir. Telefon aramasında karşı tarafa yapay zekâ kullanımı açıklanır ve onayı alınır.").font(.footnote).foregroundStyle(.secondary)
                    Text("Kaynak kodu ve lisans:").font(.footnote)
                    Link("Batvia Dub • AGPL-3.0",destination:URL(string:"https://github.com/254n6m6rkm-lang/batvia-dub")!)
                }
            }.padding(18)
        }.scrollDismissesKeyboard(.interactively).navigationTitle("Ayarlar")
    }
}
private struct Playback:View {
    let file:URL
    @State private var player:AVPlayer?
    var body:some View {
        VideoPlayer(player:player).onAppear { let p=AVPlayer(url:file); player=p; p.play() }
            .onDisappear { player?.pause(); player=nil }
    }
}
private struct MovieDubScreen:View {
    @EnvironmentObject var settings:CloudSettings
    @AppStorage("batvia.cloud.activeJob") private var savedID=""
    @State private var photo:PhotosPickerItem?
    @State private var file:URL?
    @State private var galleryOwned=false
    @State private var files=false
    @State private var source="tr"
    @State private var target="en"
    @State private var consent=false
    @State private var work:Task<Void,Never>?
    @State private var job:DubJob?
    @State private var result:URL?
    @State private var playing=false
    @State private var loading=false
    @State private var running=false
    @State private var failure=""
    private var canStart:Bool { file != nil && source != target && consent && settings.status?.ready == true && !running && !loading }
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                HStack {
                    Image(systemName:"waveform.circle.fill").font(.system(size:42)).foregroundStyle(gold)
                    VStack(alignment:.leading,spacing:4) {
                        Text("BATVIA DUB").font(.title2.bold()).tracking(2)
                        Text("Kendi sesiniz, farklı bir dilde.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                ServerState()
                if settings.status?.ready != true {
                    Panel {
                        Text("Sunucu bağlantısı gerekli").font(.headline)
                        Text("Dublaj ve klonlama motoru bulutta çalışır. Ayarlardan sunucuyu bağlayın.").font(.subheadline).foregroundStyle(.secondary)
                        NavigationLink("Sunucuyu bağla") { SettingsScreen() }.tint(gold)
                    }
                }
                Panel {
                    if let file {
                        Label(file.lastPathComponent,systemImage:"film").font(.headline).lineLimit(1)
                        Button("Videoyu kaldır",role:.destructive) { clearInput() }.disabled(running || loading)
                    } else {
                        PhotosPicker(selection:$photo,matching:.videos,preferredItemEncoding:.current) {
                            VStack(spacing:12) {
                                Image(systemName:"photo.on.rectangle.angled").font(.system(size:40)).foregroundStyle(gold)
                                Text("Galeriden video seç").font(.headline)
                                Text("Sesli MOV veya MP4 • 1–300 sn • 200 MiB").font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth:.infinity,minHeight:150)
                        }.buttonStyle(.plain).disabled(loading || running)
                        Button("Dosyalardan seç",systemImage:"folder") { files=true }.disabled(loading || running)
                    }
                    if loading { ProgressView("Video hazırlanıyor") }
                }
                Panel {
                    LanguageChoice(title:"Videonun dili",selection:$source)
                    Divider()
                    LanguageChoice(title:"Hedef dil",selection:$target)
                    Divider()
                    Label("Orijinal konuşmacı sesinden klonlama",systemImage:"person.wave.2").font(.subheadline.weight(.semibold))
                    Text("Tek konuşmacılı video. Sonuçta orijinal ses izi değiştirilir. Ses benzerliği kaynağın kalitesine bağlıdır.").font(.caption).foregroundStyle(.secondary)
                    Toggle("Sesin kullanılmasına izin var",isOn:$consent).tint(gold)
                }.disabled(running)
                if running || job != nil || !savedID.isEmpty {
                    Panel {
                        Text(job?.message ?? (savedID.isEmpty ? "Video hazırlanıyor ve yükleniyor…" : "Kayıtlı işlem")).font(.headline)
                        if let job { ProgressView(value:Double(job.progress),total:100).tint(gold) }
                        else { ProgressView() }
                        if running {
                            Button("İptal et",role:.destructive) { cancel() }
                        } else if job == nil, !savedID.isEmpty {
                            Button("İşleme yeniden bağlan") { resume(savedID) }
                        } else if let job, !job.terminal {
                            Button("İşleme yeniden bağlan") { resume(job.id) }
                        } else if let job, job.state=="done",result==nil {
                            Button("Sonucu yeniden indir") { resume(job.id) }
                        }
                    }
                }
                if let result, !running {
                    Panel {
                        Label("Son tamamlanan dublaj",systemImage:"checkmark.circle.fill").foregroundStyle(gold).font(.headline)
                        Button("Videoyu izle",systemImage:"play.circle") { playing=true }
                        ShareLink(item:result) { Label("Paylaş / Fotoğraflara kaydet",systemImage:"square.and.arrow.up") }
                    }
                }
                if !failure.isEmpty { Text(failure).foregroundStyle(.orange).font(.footnote) }
                Action(title:"Dublajı başlat",disabled:!canStart) { start() }
            }.padding(18)
        }.navigationTitle("Dublaj").navigationBarTitleDisplayMode(.inline)
        .onChange(of:photo) { _,item in
            guard let item,!loading,!running else { return }
            loading=true; failure=""
            Task {
                defer { loading=false; photo=nil }
                do {
                    guard let video=try await item.loadTransferable(type:GalleryMovie.self) else { throw CloudFailure("Video okunamadı.") }
                    clearInput(); file=video.url; galleryOwned=true
                } catch { failure=error.localizedDescription }
            }
        }
        .fileImporter(isPresented:$files,allowedContentTypes:[.movie]) { response in
            switch response {
            case .success(let url):
                guard !running, !loading else { return }
                loading=true; failure=""
                Task {
                    defer { loading=false }
                    do {
                        try await VideoLimits.inspect(url, copying: false)
                        clearInput(); file=url
                    } catch { failure=error.localizedDescription }
                }
            case .failure(let error): failure=error.localizedDescription
            }
        }
        .sheet(isPresented:$playing) { if let result { Playback(file:result).presentationDragIndicator(.visible) } }
        .task {
            await settings.refresh()
            if !savedID.isEmpty, job==nil, !running { resume(savedID) }
        }
    }
    private func clearInput() {
        if galleryOwned, let file { try? FileManager.default.removeItem(at:file.deletingLastPathComponent()) }
        file=nil; galleryOwned=false; consent=false; failure=""
    }
    private func start() {
        guard canStart,let file,let client=settings.client else { return }
        running=true; failure=""; job=nil
        let from=source,to=target
        work=Task {
            defer { running=false }
            do {
                let submitted=try await client.submit(file,source:from,target:to)
                savedID=submitted.id; job=submitted
                try await monitor(client,submitted.id)
            } catch is CancellationError {} catch { failure=error.localizedDescription }
        }
    }
    private func resume(_ id:String) {
        guard !running,let client=settings.client else { return }
        running=true; failure=""
        work=Task {
            defer { running=false }
            do { try await monitor(client,id) }
            catch is CancellationError {} catch { failure=error.localizedDescription }
        }
    }
    private func monitor(_ client:CloudClient,_ id:String) async throws {
        while !Task.isCancelled {
            let next=try await client.job(id); job=next
            if next.state=="done" {
                let output = try await client.download(id)
                if let previous = result {
                    try? FileManager.default.removeItem(at: previous.deletingLastPathComponent())
                }
                result=output; savedID=""; return
            }
            if next.terminal { savedID=""; if next.state=="failed" { failure=next.message }; return }
            try await Task.sleep(for:.seconds(2))
        }
    }
    private func cancel() {
        work?.cancel()
        if let client=settings.client,let job {
            Task {
                do { try await client.cancel(job.id); savedID=""; self.job=nil }
                catch { failure=error.localizedDescription }
            }
        }
        running=false
    }
}
private struct LanguageChoice:View {
    let title:String
    @Binding var selection:String
    var body:some View {
        Picker(title,selection:$selection) {
            Text("Türkçe").tag("tr")
            Text("English").tag("en")
        }.pickerStyle(.menu).tint(gold)
    }
}
@MainActor private final class TurnRecorder:ObservableObject {
    @Published var recording=false
    private var recorder:AVAudioRecorder?
    private var url:URL?
    func start() async throws {
        let permitted=await withCheckedContinuation { (continuation:CheckedContinuation<Bool,Never>) in
            AVAudioSession.sharedInstance().requestRecordPermission { continuation.resume(returning:$0) }
        }
        guard permitted else { throw CloudFailure("Mikrofon izni verilmedi.") }
        let session=AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord,mode:.voiceChat,options:[.defaultToSpeaker])
        try session.setActive(true)
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
        let recorder=try AVAudioRecorder(url:file,settings:[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:16000,
                                                           AVNumberOfChannelsKey:1,AVEncoderBitRateKey:48000])
        guard recorder.record(forDuration:19) else { throw CloudFailure("Ses kaydı başlatılamadı.") }
        self.recorder=recorder; url=file; recording=true
    }
    func stop()->URL? {
        recorder?.stop(); recorder=nil; recording=false
        let output=url; url=nil
        try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
        return output
    }
}
private struct CallScreen:View {
    @EnvironmentObject var settings:CloudSettings
    @Environment(\.scenePhase) private var scene
    @StateObject private var recorder=TurnRecorder()
    @State private var speech=AVSpeechSynthesizer()
    @State private var source="tr"
    @State private var target="en"
    @State private var number=""
    @State private var accepted=false
    @State private var confirmation=false
    @State private var call:PhoneCall?
    @State private var client:CloudClient?
    @State private var poll:Task<Void,Never>?
    @State private var autoStop:Task<Void,Never>?
    @State private var busy=false
    @State private var failure=""
    @State private var lastReply=0
    @State private var readAloud=true
    @FocusState private var focused:Bool
    private var live:Bool { call != nil && call?.state != "ended" }
    private var allowed:Bool { settings.status?.calls == true && !live && !busy && accepted && source != target && number.range(of:"^\\+[1-9][0-9]{6,14}$",options:.regularExpression) != nil }
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                Panel {
                    Label("Batvia Live Call",systemImage:"phone.waveform.fill").font(.title2.bold()).foregroundStyle(gold)
                    Text("İnternet üzerinden telefon numarası arayın. Konuşmalar sırayla çevrilir; normal GSM görüşmesine müdahale edilmez. Karşı tarafın onayı zorunludur.").font(.subheadline).foregroundStyle(.secondary)
                    ServerState()
                    if settings.status?.calls != true {
                        Text("Telefon sağlayıcısı bağlı değil. Arama özelliği sunucu ve yetkili telefon hesabı yapılandırıldığında açılır.").font(.footnote).foregroundStyle(.orange)
                        NavigationLink("Bağlantı ayarları") { SettingsScreen() }
                    }
                    TextField("+90…",text:$number).keyboardType(.phonePad).focused($focused)
                        .padding(12).background(canvas,in:RoundedRectangle(cornerRadius:12)).disabled(live || busy)
                    LanguageChoice(title:"Benim dilim",selection:$source).disabled(live || busy)
                    LanguageChoice(title:"Karşı taraf",selection:$target).disabled(live || busy)
                    Toggle("Ücretli arama ve yapay zekâ çevirisini kabul ediyorum",isOn:$accepted).disabled(live || busy)
                    Action(title:"Çevirili aramayı başlat",symbol:"phone.fill",disabled:!allowed) { focused=false; confirmation=true }
                }
                if let call {
                    Panel {
                        Text(call.message).font(.headline)
                        if !call.reply.isEmpty {
                            Text("Karşı tarafın çevirisi").font(.caption).foregroundStyle(.secondary)
                            Text(call.reply).font(.title3)
                            Button("Tekrar dinle",systemImage:"speaker.wave.2") { speak(call.reply) }
                        }
                        Toggle("Yanıtı sesli oku",isOn:$readAloud)
                        if live {
                            Action(title:recorder.recording ? "Bitir ve çevir" : "Konuş (en fazla 19 sn)",symbol:recorder.recording ? "stop.fill":"mic.fill",
                                   disabled:busy || (call.state != "owner" && !recorder.recording)) {
                                if recorder.recording { send() } else { record() }
                            }
                            Button("Görüşmeyi bitir",systemImage:"phone.down.fill",role:.destructive) { end() }.buttonStyle(.bordered)
                        }
                    }
                }
                if busy { ProgressView() }
                if !failure.isEmpty { Text(failure).foregroundStyle(.orange).font(.footnote) }
                Text("Azami 5 dakika • Acil çağrılar için uygun değildir • Ekrandan çıkınca arama sonlandırılır.").font(.caption).foregroundStyle(.secondary)
            }.padding(18)
        }.scrollDismissesKeyboard(.interactively).navigationTitle("Aramalar")
        .confirmationDialog("Bu numarayı aramak istiyor musunuz?",isPresented:$confirmation,titleVisibility:.visible) {
            Button("Aramayı başlat") { dial() }
            Button("İptal",role:.cancel) {}
        } message: { Text("Telefon operatörü dakika ücreti alabilir.") }
        .task { await settings.refresh() }
        .onDisappear { end() }
        .onChange(of:scene) { _,phase in if phase == .background { end() } }
    }
    private func dial() {
        guard allowed,let api=settings.client else { return }
        busy=true; failure=""; lastReply=0; client=api
        Task {
            defer { busy=false }
            do {
                let new=try await api.dial(number:number,source:source,target:target)
                call=new; beginPoll(api,new.id)
            } catch { failure=error.localizedDescription }
        }
    }
    private func beginPoll(_ api:CloudClient,_ id:String) {
        poll?.cancel()
        poll=Task {
            var retries=0
            while !Task.isCancelled {
                do {
                    let updated=try await api.call(id)
                    guard !Task.isCancelled else { return }
                    call=updated; retries=0
                    if updated.reply_id>lastReply {
                        lastReply=updated.reply_id
                        if readAloud && !recorder.recording { speak(updated.reply) }
                    }
                    if updated.state=="ended" { return }
                } catch is CancellationError { return } catch {
                    retries+=1
                    failure="Görüşme bağlantısı kesildi; yeniden deneniyor."
                    if retries>=3 { end(); return }
                }
                do { try await Task.sleep(for:.seconds(1)) } catch { return }
            }
        }
    }
    private func record() {
        guard call?.state=="owner",!busy else { return }
        speech.stopSpeaking(at:.immediate)
        busy=true
        Task {
            defer { busy=false }
            do {
                try await recorder.start()
                autoStop?.cancel()
                autoStop=Task {
                    do { try await Task.sleep(for:.seconds(19)) } catch { return }
                    if recorder.recording { send() }
                }
            } catch { failure=error.localizedDescription }
        }
    }
    private func send() {
        autoStop?.cancel()
        guard let file=recorder.stop() else { return }
        guard let client,let id=call?.id else { try? FileManager.default.removeItem(at:file); return }
        busy=true
        Task {
            defer { busy=false; try? FileManager.default.removeItem(at:file) }
            do { call=try await client.turn(id,file:file) }
            catch { failure=error.localizedDescription }
        }
    }
    private func speak(_ text:String) {
        guard !text.isEmpty,!recorder.recording else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback,mode:.spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        speech.stopSpeaking(at:.immediate)
        let utterance=AVSpeechUtterance(string:text)
        utterance.voice=AVSpeechSynthesisVoice(language:source=="tr" ? "tr-TR":"en-US")
        speech.speak(utterance)
    }
    private func end() {
        autoStop?.cancel(); poll?.cancel()
        if let file=recorder.stop() { try? FileManager.default.removeItem(at:file) }
        speech.stopSpeaking(at:.immediate)
        guard let client,let id=call?.id,live else { return }
        call=nil; busy=false
        Task { do { try await client.hangup(id) } catch { failure=error.localizedDescription } }
    }
}

private enum VideoLimits {
    static func checkSpace(for bytes: Int64) throws {
        let volume = try FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        if let free = volume.volumeAvailableCapacity, Int64(free) < bytes + 128 * 1024 * 1024 {
            throw CloudFailure("Boş alan yetersiz. Yer açıp yeniden deneyin.")
        }
    }

    static func inspect(_ url: URL, copying: Bool) async throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let size = info.fileSize, size > 0, size <= 200 * 1024 * 1024 else {
            throw CloudFailure("Video okunamadı veya 200 MiB sınırını aşıyor.")
        }
        try checkSpace(for: copying ? Int64(size) : 0)
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        guard duration.seconds.isFinite, (1.0...300.0).contains(duration.seconds) else {
            throw CloudFailure("1 saniye ile 5 dakika arasında bir video seçin.")
        }
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        guard !video.isEmpty, !audio.isEmpty else { throw CloudFailure("Sesli bir video seçin.") }
        try Task.checkCancellation()
    }
}

private struct SpeechStudio: View {
    @State private var script = ""
    @State private var language = "tr"
    @State private var rate = 0.48
    @State private var speaker = AVSpeechSynthesizer()
    @State private var issue = ""
    @FocusState private var editing: Bool
    @Environment(\.scenePhase) private var phase
    private var clean: String { script.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label("BATVIA DUB", systemImage: "waveform.circle.fill")
                    .font(.headline).tracking(2).foregroundStyle(gold)
                Panel {
                    Text("Metin").font(.headline)
                    TextField("Seslendirmek istediğin metni yaz…", text: $script, axis: .vertical)
                        .lineLimit(5...10).focused($editing)
                        .onChange(of: script) { _, value in
                            if value.count > 1500 { script = String(value.prefix(1500)) }
                        }
                    HStack {
                        Text("\(script.count) / 1500").font(.caption.monospacedDigit())
                        Spacer()
                        Button("Temizle") { stop(); script = ""; issue = "" }
                    }
                }
                Panel {
                    LanguageChoice(title: "Okuma dili", selection: $language)
                    Divider()
                    Text("Okuma hızı • \(Int((rate / 0.48 * 100).rounded()))%")
                    Slider(value: $rate, in: 0.24...0.72, step: 0.024)
                    Text("iPhone’un sistem sesi kullanılır. Metin Batvia sunucusuna gönderilmez. Bu modda çeviri ve ses klonlama yapılmaz.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
                Action(title: "Seslendir", symbol: "play.fill", disabled: clean.isEmpty) { play() }
                Button("Durdur", systemImage: "stop.fill") { stop() }.frame(maxWidth: .infinity)
            }.padding(18)
        }.navigationTitle("Seslendirme").scrollDismissesKeyboard(.interactively)
        .onDisappear { stop() }
        .onChange(of: phase) { _, value in if value == .background { stop() } }
    }
    private func stop() { speaker.stopSpeaking(at: .immediate) }
    private func play() {
        editing = false
        stop()
        issue = ""
        guard let voice = AVSpeechSynthesisVoice(language: language == "tr" ? "tr-TR" : "en-US") else {
            issue = "Bu dil için iPhone ayarlarından bir ses indirin."
            return
        }
        let line = AVSpeechUtterance(string: clean)
        line.voice = voice
        line.rate = Float(rate)
        speaker.speak(line)
    }
}

@main struct BatviaCloudApp:App {
    @StateObject private var settings=CloudSettings()
    var body:some Scene {
        WindowGroup {
            TabView {
                NavigationStack { SpeechStudio() }.tabItem { Label("Seslendir",systemImage:"waveform") }
                NavigationStack { MovieDubScreen() }.tabItem { Label("Dublaj",systemImage:"film") }
                NavigationStack { CallScreen() }.tabItem { Label("Aramalar",systemImage:"phone") }
                NavigationStack { SettingsScreen() }.tabItem { Label("Ayarlar",systemImage:"gearshape") }
            }.environmentObject(settings).tint(gold).preferredColorScheme(.dark)
        }
    }
}
