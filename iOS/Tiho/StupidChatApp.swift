import SwiftUI
import PhotosUI
import AVKit
import WebKit
import UniformTypeIdentifiers

@main struct StupidChatApp: App {
    @UIApplicationDelegateAdaptor(PushRegistration.self) var push
    @AppStorage("appearance") var appearance = "Системная"
    @AppStorage("palette") var palette = Palette.ocean
    @StateObject private var chat = Chat(preview: Self.previewEnabled)
    private static var previewEnabled: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--ui-preview")
        #else
        false
        #endif
    }
    var body: some Scene { WindowGroup { RootView().environmentObject(chat).tint(palette.color).preferredColorScheme(appearance == "Светлая" ? .light : appearance == "Тёмная" ? .dark : nil) } }
}
enum Palette: String, CaseIterable {
    case ocean = "Океан", lilac = "Сирень", forest = "Лес"
    var color: Color {
        switch self {
        case .ocean: Color(red:0.15,green:0.51,blue:0.84)
        case .lilac: Color(red:0.57,green:0.38,blue:0.82)
        case .forest: Color(red:0.12,green:0.54,blue:0.40)
        }
    }
}
struct AppearanceView: View {
    @AppStorage("appearance") var appearance = "Системная"
    @AppStorage("palette") var palette = Palette.ocean
    @AppStorage("pattern") var pattern = true
    var body: some View {
        Form {
            Section {
                ZStack {
                    ChatWallpaper()
                    VStack(spacing:8) {
                        MessageBubble(message:Message(text:"Привет!",mine:false),onPlay:{},onVideo:{})
                        MessageBubble(message:Message(text:"Увидимся вечером?"),onPlay:{},onVideo:{})
                    }.padding(12)
                }.clipShape(RoundedRectangle(cornerRadius:16)).listRowInsets(EdgeInsets())
            }
            Picker("Тема",selection:$appearance) { ForEach(["Системная","Светлая","Тёмная"],id:\.self) {Text($0)} }
            Picker("Цвет",selection:$palette) {ForEach(Palette.allCases,id:\.self) {Text($0.rawValue).tag($0)}}
            Toggle("Узор в чате",isOn:$pattern)
        }.navigationTitle("Оформление")
    }
}
enum ChatTheme {
    static let background=Color(uiColor:.systemGroupedBackground)
    static let outgoing=Color(uiColor:UIColor { $0.userInterfaceStyle == .dark ? UIColor(red:0.15,green:0.30,blue:0.43,alpha:1):UIColor(red:0.85,green:0.94,blue:1,alpha:1) })
    static let incoming=Color(uiColor:.secondarySystemGroupedBackground)
    static let wallpaper=Color(uiColor:UIColor { $0.userInterfaceStyle == .dark ? UIColor(red:0.06,green:0.10,blue:0.15,alpha:1):UIColor(red:0.91,green:0.94,blue:0.96,alpha:1) })
}
struct AnimatedImage: UIViewRepresentable {
    let data: Data
    func makeUIView(context: Context) -> WKWebView {
        let config=WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
        let view=WKWebView(frame:.zero,configuration:config)
        view.isOpaque=false; view.backgroundColor = .clear; view.scrollView.isScrollEnabled=false; view.isUserInteractionEnabled=false
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        guard view.url == nil else { return }
        view.loadHTMLString("<meta name='viewport' content='width=device-width,initial-scale=1'><style>body{margin:0;background:transparent}img{width:100%;height:100%;object-fit:cover;position:absolute}</style><img src='data:image/gif;base64,\(data.base64EncodedString())'>",baseURL:nil)
    }
}
struct Avatar: View {
    @AppStorage("palette") private var palette = Palette.ocean
    private var accent: Color { palette.color }
    let profile: Profile
    var size: CGFloat = 52
    var body: some View {
        ZStack {
            LinearGradient(colors:[accent,Color(red:0.48,green:0.39,blue:0.84)],startPoint:.topLeading,endPoint:.bottomTrailing)
            Text(String(profile.name.hasPrefix("@") ? profile.name.dropFirst().prefix(1):profile.name.prefix(1)).uppercased()).font(.system(size:size*0.40,weight:.semibold)).foregroundStyle(.white)
            if let data=profile.avatar {
                if String(data:data.prefix(3),encoding:.ascii)=="GIF" {AnimatedImage(data:data).id(data.hashValue)}
                else if let image=UIImage(data:data) {Image(uiImage:image).resizable().scaledToFill()}
            }
        }.frame(width:size,height:size).clipShape(Circle()).accessibilityLabel("Аватар: \(profile.name)")
    }
}
struct RootView: View {
    @EnvironmentObject var chat: Chat
    @Environment(\.scenePhase) var phase
    @SwiftUI.State private var selected=1
    @SwiftUI.State private var askName=false
    @SwiftUI.State private var promptedAccount:String?
    var body: some View {
        Group {
        if chat.authLocked || chat.state.username == nil {NavigationStack {AuthenticationView()}} else {
        TabView(selection:$selected) {
            ContactsView().tabItem { Label("Контакты",systemImage:"person.crop.circle") }.tag(0)
            ChatListView().tabItem { Label("Чаты",systemImage:"bubble.left.and.bubble.right.fill") }.badge(chat.allPeers.reduce(0) {$0+chat.unread(for:$1)}).tag(1)
            SettingsView().tabItem { Label("Настройки",systemImage:"gearshape") }.tag(2)
        }
        }
        }
        .alert("stupidchat",isPresented:Binding(get:{!chat.error.isEmpty},set:{if !$0 {chat.error=""}})) {
            Button("Понятно") { chat.error="" }
        } message: { Text(chat.error) }
        .sheet(isPresented:$askName) {NamePromptView()}
        .task(id:(chat.state.username ?? "")+String(chat.authLocked)+chat.allPeers.map(\.id).joined(separator:",")) {if !chat.authLocked {await chat.resolveContactTags()}}
        .onChange(of:chat.authLocked) {_,locked in if locked {promptedAccount=nil}}
        .onChange(of:chat.state.profile) {_,_ in chat.accountProfileChanged()}
        .task(id:phase) { guard phase == .active else {chat.peerOnline=nil;return}; if PushRegistration.supported && UserDefaults.standard.bool(forKey:"pushEnabled") { UIApplication.shared.registerForRemoteNotifications() }; while !Task.isCancelled { await chat.poll();if !chat.authLocked,let id=chat.state.account?.id,chat.state.username != nil,promptedAccount != id {promptedAccount=id;if !chat.state.profile.hasDisplayName {askName=true}}; try? await Task.sleep(for:.seconds(3)) } }
    }
}
struct ChatListView: View {
    @AppStorage("palette") private var palette = Palette.ocean
    private var accent: Color { palette.color }
    @EnvironmentObject var chat: Chat
    @SwiftUI.State private var search=""
    @SwiftUI.State private var filter="Все"
    @SwiftUI.State private var addContact=false
    @SwiftUI.State private var archives=false
    var body: some View {
        NavigationStack {
            VStack(spacing:0) {
                HStack(spacing:24) {
                    ForEach(["Все","Непрочитанные","Медиа"],id:\.self) { item in
                        Button { filter=item } label: {
                            VStack(spacing:10) {
                                Text(item).font(.subheadline.weight(.semibold))
                                Capsule().fill(filter == item ? accent:.clear).frame(height:3)
                            }.foregroundStyle(filter == item ? accent:Color.secondary)
                        }.buttonStyle(.plain).fixedSize(horizontal:true,vertical:false)
                    }
                    Spacer(minLength:0)
                }.padding(.horizontal,20).padding(.top,8).background(Color(uiColor:.systemBackground))
                if chat.allPeers.isEmpty {emptyInbox}
                else {
                    List {
                        Button(archives ? "Скрыть архив":"Показать архив") {archives.toggle()}.font(.caption)
                        ForEach(chat.allPeers.filter {visible($0)},id: \.id) {peer in
                            NavigationLink {ConversationView(contactID:peer.id)} label: {ConversationRow(peer:peer)}
                                .accessibilityIdentifier("conversationRow")
                        }
                    }.listStyle(.plain)
                }
            }
            .navigationTitle("Чаты").navigationBarTitleDisplayMode(.large)
            .searchable(text:$search,prompt:"Поиск сообщений и людей")
            .toolbar {
                ToolbarItem(placement:.topBarLeading) { Image("StupidLogo").resizable().frame(width:30,height:30).clipShape(RoundedRectangle(cornerRadius:8)).accessibilityLabel("stupidchat") }
                ToolbarItem(placement:.topBarTrailing) { Button { addContact=true } label: { Image(systemName:"square.and.pencil") }.accessibilityLabel("Добавить контакт") }
            }
            .sheet(isPresented:$addContact) { NavigationStack {ConnectionView()} }
        }
    }
    private func visible(_ peer: Invite) -> Bool {
        let messages=chat.messages(for:peer.id),profile=chat.profile(for:peer)
        let matches=search.isEmpty || profile.name.localizedCaseInsensitiveContains(search) || messages.contains {$0.visible && $0.text.localizedCaseInsensitiveContains(search)}
        let archived=chat.state.archivedPeers?.contains(peer.id) == true
        return matches && (!archived || archives) && (filter != "Непрочитанные" || chat.unread(for:peer)>0) && (filter != "Медиа" || messages.contains {$0.visible && ["photo","video","voice"].contains($0.kind)})
    }
    private var emptyInbox: some View {
        VStack(spacing:18) {
            Spacer()
            Image("StupidLogo").resizable().scaledToFit().frame(width:112,height:112).clipShape(RoundedRectangle(cornerRadius:27))
            Text("Начни с одного «привет»").font(.title2.bold())
            Text("Добавь близкого человека.\nВаш разговор останется вашим.").font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { addContact=true } label: { Label("Начать общение",systemImage:"square.and.pencil").font(.headline).padding(.horizontal,20).padding(.vertical,10) }.buttonStyle(.borderedProminent).clipShape(Capsule())
            Spacer(); Label("Сквозное шифрование",systemImage:"lock.fill").font(.caption).foregroundStyle(.secondary).padding(.bottom,28)
        }.frame(maxWidth:.infinity).background(ChatTheme.background)
    }
}
struct ConversationRow: View {
    @AppStorage("palette") private var palette = Palette.ocean
    private var accent: Color { palette.color }
    @EnvironmentObject var chat: Chat
    let peer: Invite
    private var profile: Profile {chat.profile(for:peer)}
    private var messages: [Message] {chat.messages(for:peer.id)}
    var body: some View {
        HStack(alignment:.top,spacing:12) {
            Avatar(profile:profile,size:60)
            VStack(alignment:.leading,spacing:7) {
                HStack {
                    Text(profile.name).font(.headline).lineLimit(1)
                    Spacer()
                    if let last=messages.last(where:{$0.visible}) { Text(last.date,style:.time).font(.caption).foregroundStyle(.secondary) }
                }
                HStack(alignment:.top) {
                    Text(preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(2).frame(maxWidth:.infinity,alignment:.leading)
                    if chat.unread(for:peer)>0 { Text("\(chat.unread(for:peer))").font(.caption.bold()).foregroundStyle(.white).padding(.horizontal,7).padding(.vertical,4).background(accent,in:Capsule()) }
                }
            }.padding(.top,3)
        }.padding(.vertical,6)
    }
    private var preview: String {
        guard let last=messages.last(where:{$0.visible}) else { return "Написать сообщение" }
        let value: String
        switch last.kind { case "photo": value="📷 Фото"; case "video":value="📹 Видео"; case "voice":value="🎤 Голосовое сообщение"; case "profile":value="Профиль обновлён"; default:value=last.text }
        return (last.mine ? "Вы: ":"")+value
    }
}
struct ContactsView: View {
    @EnvironmentObject var chat: Chat
    @SwiftUI.State private var search=""
    @SwiftUI.State private var add=false
    var body: some View {
        NavigationStack {
            List {
                Button { add=true } label: { Label("Найти по @логину",systemImage:"person.badge.plus") }
                ForEach(chat.allPeers.filter {search.isEmpty || chat.profile(for:$0).name.localizedCaseInsensitiveContains(search)},id: \.id) {peer in
                    NavigationLink {ConversationView(contactID:peer.id)} label: {
                        HStack(spacing:14) {Avatar(profile:chat.profile(for:peer));VStack(alignment:.leading,spacing:4) {Text(chat.profile(for:peer).name).font(.headline);Text(peer.name).font(.caption).foregroundStyle(.secondary)}}
                    }
                }
            }.navigationTitle("Контакты").navigationBarTitleDisplayMode(.inline).searchable(text:$search,prompt:"Поиск")
                .sheet(isPresented:$add) { NavigationStack {ConnectionView()} }
        }
    }
}
struct ChatWallpaper: View {
    @EnvironmentObject var chat: Chat
    @AppStorage("pattern") private var pattern = true
    @AppStorage("palette") private var palette = Palette.ocean
    private var accent: Color { palette.color }
    @ViewBuilder private var customBackground:some View {
        if let id=chat.state.peer?.id,let data=chat.state.chatStyles?[id]?.wallpaper,let image=UIImage(data:data) {Image(uiImage:image).resizable().scaledToFill().clipped()}
        else {chat.state.peer.flatMap {chat.state.chatStyles?[$0.id]}.map {chatColor($0.background)} ?? ChatTheme.wallpaper}
    }
    var body: some View {
        Canvas { context,size in
            guard pattern else {return}
            for row in 0..<Int(size.height/72)+1 {
                for column in 0..<Int(size.width/72)+1 {
                    let x=CGFloat(column)*72+(row%2 == 0 ? 12:42), y=CGFloat(row)*72+20
                    var star=Path(); star.move(to:CGPoint(x:x-5,y:y)); star.addLine(to:CGPoint(x:x+5,y:y)); star.move(to:CGPoint(x:x,y:y-5)); star.addLine(to:CGPoint(x:x,y:y+5))
                    context.stroke(star,with:.color(accent.opacity(0.08)),lineWidth:1.2)
                    context.stroke(Path(ellipseIn:CGRect(x:x+23,y:y+25,width:8,height:8)),with:.color(accent.opacity(0.07)),lineWidth:1)
                }
            }
        }.background(customBackground).clipped().ignoresSafeArea()
    }
}
struct ConversationView: View {
    @AppStorage("palette") private var palette = Palette.ocean
    private var accent: Color { palette.color }
    @EnvironmentObject var chat: Chat
    var contactID: String? = nil
    @SwiftUI.State private var text=""
    @SwiftUI.State private var selection: PhotosPickerItem?
    @SwiftUI.State private var filePicker=false
    @SwiftUI.State private var preview: URL?
    @SwiftUI.State private var showVideo=false
    @SwiftUI.State private var profile=false
    @SwiftUI.State private var search=""
    @SwiftUI.State private var editing: Message?
    @SwiftUI.State private var replacement=""
    @SwiftUI.State private var removing: Message?
    @SwiftUI.State private var searching=false
    @SwiftUI.State private var reply: Message?
    @SwiftUI.State private var favorites=false
    @SwiftUI.State private var customize=false
    @SwiftUI.State private var peerPremium: PremiumInfo?
    @FocusState private var composing: Bool
    var body: some View {
        ZStack {
            ChatWallpaper()
            VStack(spacing:0) {
                if searching { TextField("Поиск в переписке",text:$search).textFieldStyle(.roundedBorder).padding(10).background(.bar) }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing:7) {
                            Label("Сообщения зашифрованы",systemImage:"lock.fill").font(.caption2).foregroundStyle(.secondary).padding(.horizontal,12).padding(.vertical,6).background(.thinMaterial,in:Capsule()).padding(.vertical,14)
                            if chat.activeMessages.isEmpty { Text("Здесь начинается ваш разговор").font(.subheadline).foregroundStyle(.secondary).padding(24) }
                            ForEach(visibleMessages) { message in
                                MessageBubble(message:message,replyText:chat.activeMessages.first(where:{$0.id==message.replyTo && $0.visible}).map {$0.text.isEmpty ? "Вложение" : $0.text},onPlay:{ if let data=message.data { chat.play(data) } },onVideo:{ openVideo(message) })
                                    .contextMenu {
                                        if message.kind=="voice",let data=message.data {Button("Расшифровать на устройстве",systemImage:"text.bubble") {chat.voiceDraft=data;chat.voiceDraftPeer=chat.state.peer?.id;Task {await chat.transcribeVoiceDraft()}}}
                                        Button("Ответить",systemImage:"arrowshape.turn.up.left") {reply=message;composing=true}
                                        Button(chat.state.starred?.contains(message.id) == true ? "Убрать из избранного" : "В избранное",systemImage:"star") {chat.toggleStar(message.id)}
                                        if !message.text.isEmpty {Button("Копировать",systemImage:"doc.on.doc") {UIPasteboard.general.string=message.text}}
                                        if message.mine {
                                            if message.kind=="text" {Button("Редактировать",systemImage:"pencil") {replacement=message.text;editing=message}}
                                            Button("Удалить у обоих",systemImage:"trash",role:.destructive) {removing=message}
                                        }
                                    }
                                    .id(message.id)
                            }
                        }.padding(.horizontal,10).padding(.bottom,12)
                    }.defaultScrollAnchor(.bottom).scrollDismissesKeyboard(.interactively)
                        .onAppear { if let id=chat.activeMessages.last(where:{$0.visible})?.id { proxy.scrollTo(id,anchor:.bottom) } }
                        .onChange(of:chat.activeMessages.count) { _,_ in if let id=chat.activeMessages.last(where:{$0.visible})?.id { withAnimation {proxy.scrollTo(id,anchor:.bottom)} }; chat.markRead() }
                }
            }
        }
        .task(id:chat.state.peer?.id) {if let account=chat.state.account,let peer=chat.state.peer {peerPremium=try? await chat.request("peerbadge/"+account.id,query:[URLQueryItem(name:"peer",value:peer.id)])}}
        .safeAreaInset(edge:.bottom,spacing:0) { composer }
        .sheet(isPresented:$customize) {ChatStyleView()}
        .sheet(isPresented:Binding(get:{chat.voiceDraft != nil},set:{if !$0 {chat.discardVoiceDraft()}})) {
            NavigationStack {
                Form {
                    Button("Прослушать") {if let data=chat.voiceDraft {chat.play(data)}}
                    Button("Расшифровать на устройстве") {Task {await chat.transcribeVoiceDraft()}}
                    if !chat.voiceTranscript.isEmpty {Text(chat.voiceTranscript).textSelection(.enabled);Button("Отправить как текст") {Task {if await chat.send(text:chat.voiceTranscript,expectedPeerID:chat.voiceDraftPeer) {chat.discardVoiceDraft()}}}}
                    Button("Отправить голосовое") {Task {if let data=chat.voiceDraft,await chat.send(kind:"voice",data:data,expectedPeerID:chat.voiceDraftPeer) {chat.discardVoiceDraft()}}}
                    Button("Удалить запись",role:.destructive) {chat.discardVoiceDraft()}
                }.navigationTitle("Голосовое сообщение")
            }.presentationDetents([.medium,.large])
        }

        .sheet(item:$editing) { message in
            NavigationStack {
                Form { TextField("Текст сообщения",text:$replacement,axis:.vertical) }
                    .navigationTitle("Редактирование")
                    .toolbar {
                        ToolbarItem(placement:.cancellationAction) {Button("Отмена") {editing=nil}}
                        ToolbarItem(placement:.confirmationAction) {Button("Сохранить") {Task {if await chat.send(text:replacement,kind:"edit",target:message.id,expectedPeerID:contactID) {editing=nil}}}.disabled(replacement.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)}
                    }
            }.presentationDetents([.medium,.large])
        }
        .confirmationDialog("Удалить сообщение у обоих?",isPresented:Binding(get:{removing != nil},set:{if !$0 {removing=nil}}),titleVisibility:.visible,presenting:removing) {message in
            Button("Удалить у обоих",role:.destructive) {Task {await chat.send(kind:"delete",target:message.id,expectedPeerID:contactID)}}
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden,for:.tabBar)
        .toolbar {
            ToolbarItemGroup(placement:.keyboard) {Spacer();Button("Скрыть клавиатуру",systemImage:"keyboard.chevron.compact.down") {composing=false}}
            ToolbarItem(placement:.topBarTrailing) {Button {customize=true} label:{Image(systemName:"paintpalette")}}
            ToolbarItem(placement:.topBarTrailing) {Button {favorites.toggle()} label: {Image(systemName:favorites ? "star.fill":"star")}.accessibilityLabel("Избранные сообщения")}
            ToolbarItem(placement:.principal) {
                Button { profile=true } label: {
                    VStack(spacing:2) {
                        HStack {Text(chat.state.remoteProfile.displayed(fallback:peerPremium?.username.map {"@"+$0} ?? chat.state.peer?.name ?? "Пользователь").name).font(.headline).foregroundStyle(.primary);if peerPremium?.premium==true {PremiumBadge(kind:peerPremium?.badge ?? "star")}}
                        Text(chat.peerOnline.map { $0 ? "В сети" : "Не в сети" } ?? "Статус неизвестен").font(.system(size:11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            ToolbarItem(placement:.topBarTrailing) { Button {profile=true} label: {Avatar(profile:chat.state.remoteProfile.displayed(fallback:peerPremium?.username.map {"@"+$0} ?? chat.state.peer?.name ?? "Пользователь"),size:34)}.accessibilityLabel("Профиль собеседника") }
            ToolbarItem(placement:.topBarTrailing) { Button {searching.toggle(); if !searching {search=""}} label: {Image(systemName:"magnifyingglass")}.accessibilityLabel("Поиск в переписке") }
        }
        .sheet(isPresented:$profile) { NavigationStack { PeerProfileView() } }
        .sheet(isPresented:$showVideo,onDismiss:{if let preview {try? FileManager.default.removeItem(at:preview)};preview=nil}) { if let preview { VideoPlayer(player:AVPlayer(url:preview)).ignoresSafeArea() } }
        .onAppear {if let contactID {_ = chat.selectPeer(contactID)};chat.markRead()}
        .onChange(of:selection) { _,item in let intendedPeer=chat.state.peer?.id;Task { do { if let data=try await item?.loadTransferable(type:Data.self),chat.state.peer?.id==intendedPeer { await chat.send(kind:item?.supportedContentTypes.contains(where:{$0.conforms(to:.movie)}) == true ? "video":"photo",data:data,expectedPeerID:contactID) } } catch {chat.error=error.localizedDescription};selection=nil } }
        .fileImporter(isPresented:$filePicker,allowedContentTypes:[.image,.movie]) { result in
            do {
                let url=try result.get();let allowed=url.startAccessingSecurityScopedResource();defer {if allowed {url.stopAccessingSecurityScopedResource()}}
                let data=try Data(contentsOf:url);let movie=(try? url.resourceValues(forKeys:[.contentTypeKey]).contentType?.conforms(to:.movie)) ?? false
                Task {await chat.send(kind:movie ? "video":"photo",data:data,expectedPeerID:contactID)}
            } catch {chat.error=error.localizedDescription}
        }
    }
    private var visibleMessages: [Message] {chat.activeMessages.filter {$0.visible && (!favorites || chat.state.starred?.contains($0.id) == true) && (search.isEmpty || $0.text.localizedCaseInsensitiveContains(search))}}
    private var composer: some View {
        VStack(spacing:0) {
            if let reply {
                HStack {
                    VStack(alignment:.leading) {Text("Ответ").font(.caption.bold()).foregroundStyle(accent);Text(reply.text.isEmpty ? "Вложение" : reply.text).font(.subheadline).lineLimit(1)}
                    Spacer()
                    Button {self.reply=nil} label: {Image(systemName:"xmark.circle.fill")}.accessibilityLabel("Отменить ответ")
                }.padding(.horizontal,16).padding(.vertical,8)
            }
            if chat.recording { Text("● Запись · нажмите стоп для отправки").font(.caption).foregroundStyle(.red).padding(.top,8) }
            HStack(alignment:.bottom,spacing:12) {
                Menu {
                    PhotosPicker(selection:$selection,matching:.any(of:[.images,.videos])) {Label("Фото или видео",systemImage:"photo")}
                    Button {filePicker=true} label: {Label("Из файлов",systemImage:"folder")}
                } label: {Image(systemName:"paperclip").font(.system(size:24)).foregroundStyle(.secondary).frame(width:28,height:40)}
                TextField("Сообщение",text:$text,axis:.vertical).lineLimit(1...4).focused($composing).padding(.horizontal,13).padding(.vertical,10).background(Color(uiColor:.secondarySystemBackground),in:RoundedRectangle(cornerRadius:20)).accessibilityIdentifier("messageInput")
                if text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    Button {Task {await chat.toggleRecording()}} label: {Image(systemName:chat.recording ? "stop.circle.fill":"mic.fill").font(.system(size:25)).frame(width:34,height:40).foregroundStyle(chat.recording ? .red:accent)}.accessibilityLabel(chat.recording ? "Отправить голосовое":"Записать голосовое")
                } else {
                    Button {let value=text;Task {if await chat.send(text:value,replyTo:reply?.id,expectedPeerID:contactID) {text="";reply=nil}}} label: {
                        if chat.busy {ProgressView().frame(width:34,height:40)} else {Image(systemName:"arrow.up.circle.fill").font(.system(size:34)).frame(height:40)}
                    }.disabled(chat.busy).accessibilityLabel("Отправить сообщение")
                }
            }.padding(.horizontal,12).padding(.vertical,8)
        }.background(.bar)
    }
    private func openVideo(_ message: Message) {
        guard let data=message.data else {return}
        let url=URL.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        do {try data.write(to:url,options:.completeFileProtection);preview=url;showVideo=true} catch {chat.error=error.localizedDescription}
    }
}
struct MessageBubble: View {
    @EnvironmentObject var chat: Chat
    private var custom: ChatStyle? {chat.state.peer.flatMap {chat.state.chatStyles?[$0.id]}}
    @AppStorage("palette") private var palette = Palette.ocean
    private var accent: Color { palette.color }
    let message: Message
    var replyText: String? = nil
    let onPlay: () -> Void
    let onVideo: () -> Void
    var body: some View {
        HStack {
            if message.mine {Spacer(minLength:40)}
            VStack(alignment:.leading,spacing:7) {
                if let replyText {Text(replyText).font(.caption).lineLimit(2).foregroundStyle(.secondary).padding(8).background(accent.opacity(0.1),in:RoundedRectangle(cornerRadius:8))}
                if message.kind == "photo",let data=message.data,let image=UIImage(data:data) {Image(uiImage:image).resizable().scaledToFit().frame(maxHeight:280).clipShape(RoundedRectangle(cornerRadius:12))}
                if message.kind == "video" {Button(action:onVideo) {Label("Смотреть видео",systemImage:"play.rectangle.fill").padding(.vertical,20)}.buttonStyle(.plain).foregroundStyle(accent)}
                if message.kind == "voice" {
                    Button(action:onPlay) {
                        HStack(spacing:10) {
                            Image(systemName:"play.circle.fill").font(.system(size:34))
                            Image(systemName:"waveform").font(.title2)
                            Text("Голосовое").font(.subheadline.weight(.medium))
                        }.padding(.vertical,5)
                    }.buttonStyle(.plain).foregroundStyle(accent)
                }
                if !message.text.isEmpty {Text(message.text).font(.system(size:custom?.font ?? 17)).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)}
                HStack(spacing:4) {
                    if message.edited != nil {Text("изменено").font(.caption2)}
                    Text(message.date,style:.time).font(.system(size:10))
                    if message.mine {Image(systemName:message.delivery == "pending" ? "clock":"checkmark").font(.system(size:10,weight:.semibold)).accessibilityLabel(message.delivery == "pending" ? "Ожидает отправки":"Принято сервером")}
                }.foregroundStyle(.secondary)
            }.padding(.horizontal,11).padding(.vertical,8)
                .background(message.mine ? custom.map {chatColor($0.bubble)} ?? accent.opacity(0.23):Color.clear,in:UnevenRoundedRectangle(topLeadingRadius:17,bottomLeadingRadius:message.mine ? 17:5,bottomTrailingRadius:message.mine ? 5:17,topTrailingRadius:17))
                .background(ChatTheme.incoming,in:UnevenRoundedRectangle(topLeadingRadius:17,bottomLeadingRadius:message.mine ? 17:5,bottomTrailingRadius:message.mine ? 5:17,topTrailingRadius:17))
                .clipShape(RoundedRectangle(cornerRadius:custom?.radius ?? 17)).shadow(color:.black.opacity(0.035),radius:1,y:1).frame(maxWidth:285,alignment:message.mine ? .trailing:.leading)
            if !message.mine {Spacer(minLength:40)}
        }
    }
}
struct SettingsView: View {
    @AppStorage("palette") private var palette = Palette.ocean
    private var accent: Color { palette.color }
    @EnvironmentObject var chat: Chat
    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { EditProfileView() } label: {
                        HStack(spacing:16) {Avatar(profile:chat.ownProfile,size:66);VStack(alignment:.leading,spacing:5) {HStack {Text(chat.ownProfile.name).font(.title2.bold());if chat.premium?.premium==true {PremiumBadge(kind:chat.premium?.badge ?? "star")}};Text(chat.state.profile.bio).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)}}.padding(.vertical,8)
                    }
                }
                Section {NavigationLink("stupidchat Premium") {PremiumView()}.task {if let account=chat.state.account {chat.premium=try? await chat.request("subscription/"+account.id)}}}
                Section("Аккаунт") {
                    if chat.legacyMessageCount>0 {
                        NavigationLink("Восстановить прежнюю переписку · "+String(chat.legacyMessageCount)) {AuthenticationView()}
                    }
                    if let username=chat.state.username {
                        LabeledContent("Логин",value:username)
                        Button("Выйти") {Task {await chat.logout()}}.disabled(chat.busy)
                    } else {
                        NavigationLink("Создать логин и пароль") {AuthenticationView()}
                    }
                }
                PushSettings()
                Section {
                    NavigationLink { AppearanceView() } label: {SettingsLabel(title:"Оформление",symbol:"paintpalette.fill",color:accent)}
                    NavigationLink { ConnectionView() } label: {SettingsLabel(title:"Подключение и приглашения",symbol:"network",color:accent)}
                    NavigationLink { EditProfileView() } label: {SettingsLabel(title:"Аватарка и профиль",symbol:"person.crop.circle.fill",color:.purple)}
                    NavigationLink { SecurityView() } label: {SettingsLabel(title:"Конфиденциальность",symbol:"lock.fill",color:.blue)}
                }
                Section {
                    HStack(spacing:14) {
                        Image("StupidLogo").resizable().frame(width:46,height:46).clipShape(RoundedRectangle(cornerRadius:11))
                        VStack(alignment:.leading,spacing:4) {Text("stupidchat").font(.headline);Text("Версия 0.8.0").font(.caption).foregroundStyle(.secondary)}
                    }.padding(.vertical,4)
                    Text("Переписка загружается при открытии приложения.").font(.caption).foregroundStyle(.secondary)
                }
            }.navigationTitle("Настройки").navigationBarTitleDisplayMode(.inline)
        }
    }
}
struct SettingsLabel: View {
    let title: String
    let symbol: String
    let color: Color
    var body: some View {HStack(spacing:13) {Image(systemName:symbol).font(.system(size:17,weight:.medium)).foregroundStyle(.white).frame(width:30,height:30).background(color,in:RoundedRectangle(cornerRadius:7));Text(title)}}
}
struct EditProfileView: View {
    @EnvironmentObject var chat: Chat
    @Environment(\.dismiss) private var dismiss
    @SwiftUI.State private var avatar: PhotosPickerItem?
    @SwiftUI.State private var banner: PhotosPickerItem?
    var body: some View {
        Form {
            Section {ProfileHeader(profile:chat.state.profile).listRowInsets(EdgeInsets())}
            Section {
                if let upload=chat.state.accountProfileUpload {
                    ProgressView("Профиль аккаунта · отправка",value:Double(upload.nextPiece)/Double(max(1,(upload.body.utf8.count+8191)/8192)))
                } else if chat.state.accountProfileDirty == true {
                    Label("Изменения ожидают синхронизации",systemImage:"arrow.triangle.2.circlepath")
                } else if chat.state.accountProfileRevision != nil {
                    Label("Профиль синхронизирован с аккаунтом",systemImage:"checkmark.icloud")
                }
                Text("На телефоне и Mac войдите под одним логином. Имя, аватар и баннер обновляются через сервер Mac.").font(.caption).foregroundStyle(.secondary)
            }
            Section("О вас") {TextField("Имя",text:$chat.state.profile.name);TextField("О себе",text:$chat.state.profile.bio,axis:.vertical)}
            Section {
                PhotosPicker("Фото или GIF на аватарку",selection:$avatar,matching:.images)
                PhotosPicker("Изменить баннер",selection:$banner,matching:.images)
                if let progress=chat.profileUploadProgress {ProgressView(progress == 0 ? "Ожидаем подтверждения первой части" : "Отправка профиля · " + progress.formatted(.percent),value:progress).font(.caption)}
                Button("Отправить обновлённый профиль") {chat.state.accountProfileDirty=true;chat.persist();chat.scheduleAccountProfileSync();Task {await chat.publishProfileIfNeeded(force:true)}}.disabled(chat.busy)
            }
        }.navigationTitle("Мой профиль").navigationBarTitleDisplayMode(.inline)
            .toolbar {ToolbarItem(placement:.topBarTrailing) {Button("Готово") {chat.persist();Task {await chat.publishProfileIfNeeded()};dismiss()}}}
            .onDisappear {chat.persist();Task {await chat.publishProfileIfNeeded()}}
            .onChange(of:avatar) {_,item in Task {if let data=try? await item?.loadTransferable(type:Data.self),let prepared=Chat.optimizedImage(data,maxDimension:320,targetBytes:192*1024,preserveGIF:true),prepared.count<2*1024*1024 {chat.state.profile.avatar=prepared;chat.persist();await chat.publishProfileIfNeeded()} else {chat.error="Аватарка должна быть меньше 2 МБ"}}}
            .onChange(of:banner) {_,item in Task {if let data=try? await item?.loadTransferable(type:Data.self),let prepared=Chat.optimizedImage(data,maxDimension:960,targetBytes:192*1024,preserveGIF:false),prepared.count<2*1024*1024 {chat.state.profile.banner=prepared;chat.persist();await chat.publishProfileIfNeeded()} else {chat.error="Баннер должен быть меньше 2 МБ"}}}
    }
}
struct ProfileHeader: View {
    @AppStorage("palette") private var palette = Palette.ocean
    private var accent: Color { palette.color }
    let profile: Profile
    var body: some View {
        ZStack(alignment:.bottomLeading) {
            LinearGradient(colors:[accent,.indigo,Color(red:0.10,green:0.10,blue:0.25)],startPoint:.topLeading,endPoint:.bottomTrailing)
            if let data=profile.banner,let image=UIImage(data:data) {Image(uiImage:image).resizable().scaledToFill().frame(height:190).clipped()}
            LinearGradient(colors:[.clear,.black.opacity(0.5)],startPoint:.center,endPoint:.bottom)
            HStack(spacing:14) {Avatar(profile:profile,size:64).overlay(Circle().stroke(.white.opacity(0.8),lineWidth:2));Text(profile.name).font(.title2.bold()).foregroundStyle(.white)}.padding(18)
        }.frame(height:190).clipped()
    }
}
struct PeerProfileView: View {
    @AppStorage("palette") private var palette = Palette.ocean
    private var accent: Color { palette.color }
    @EnvironmentObject var chat: Chat
    @SwiftUI.State private var details:PremiumInfo?
    private var tag:String? {details?.username ?? (chat.state.peer?.name.hasPrefix("@") == true ? String(chat.state.peer!.name.dropFirst()):nil)}
    private var profile: Profile {chat.state.remoteProfile.displayed(fallback:tag.map {"@"+$0} ?? chat.state.peer?.name ?? "Пользователь")}
    var body: some View {
        List {
            Section {ProfileHeader(profile:profile).listRowInsets(EdgeInsets())}
            if let progress=chat.attachmentProgress {Section {ProgressView("Получение обновлений…",value:progress)}}
            Section {if let tag {LabeledContent("Логин",value:"@"+tag).textSelection(.enabled)};Label(chat.peerOnline == true ? "В сети":"Не в сети",systemImage:"circle.fill").foregroundStyle(.secondary)}
            Section("О себе") {Text(profile.bio)}
            Section {Label("Сквозное шифрование",systemImage:"lock.fill").foregroundStyle(accent)}
        }.navigationTitle(profile.name).navigationBarTitleDisplayMode(.inline).task {if let account=chat.state.account,let peer=chat.state.peer {details=try? await chat.request("peerbadge/"+account.id,query:[URLQueryItem(name:"peer",value:peer.id)])}}
    }
}
struct ConnectionView: View {
    @EnvironmentObject var chat: Chat
    @SwiftUI.State private var serverAddress=""
    @SwiftUI.State private var accessKey=""
    @SwiftUI.State private var invite=""
    @SwiftUI.State private var tag=""
    @SwiftUI.State private var found: Invite?
    @SwiftUI.State private var finding=false
    var body: some View {
            Form {
                Section("Найти человека") {
                    TextField("@логин",text:$tag).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Найти") {finding=true;Task {found=await chat.findUser(tag);finding=false}}.disabled(finding || tag.isEmpty)
                    if let found {
                        Text(found.name).font(.headline)
                        if chat.allPeers.contains(where:{$0.id==found.id}) {
                            NavigationLink("Открыть чат") {ConversationView(contactID:found.id)}
                        } else {
                            Button("Добавить и написать") {if let data=try? JSONEncoder().encode(found) {chat.addPeer(data.base64EncodedString())}}
                        }
                    }
                }
                Section("Сервер") {
                    TextField("https://адрес-сервера",text:$serverAddress).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Ключ доступа к частному серверу",text:$accessKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if Deployment.discoveryURL != nil {
                        Toggle("Автоматически находить сервер",isOn:Binding(get:{chat.state.automaticEndpoint != false},set:{chat.state.automaticEndpoint=$0;chat.persist()}))
                        Button("Найти актуальный адрес") {Task {do {_ = try await chat.refreshEndpoint(force:true);serverAddress=chat.state.server} catch {chat.error="Не удалось получить подписанный адрес: \(error.localizedDescription)"}}}.disabled(chat.busy)
                    }
                    Button("Проверить и сохранить") {Task {await configure()}}.disabled(chat.busy)
                    LabeledContent("Состояние",value:chat.connection).font(.caption)

                    Text("На обоих iPhone нужен один HTTPS-адрес. Сервер на Mac должен оставаться включённым. При смене адреса используйте тот же сервер: ключи и история сохранятся.").font(.caption).foregroundStyle(.secondary)
                }
                if !chat.invitation.isEmpty {
                    Section("Приглашение") {
                        ShareLink(item:chat.invitation) {Label("Поделиться моим приглашением",systemImage:"square.and.arrow.up")}
                        Group {
                            TextField("Приглашение собеседника",text:$invite,axis:.vertical).textInputAutocapitalization(.never).autocorrectionDisabled()
                            Button("Добавить контакт") {chat.addPeer(invite)}.disabled(invite.isEmpty)
                        }
                        Text("Обменяйтесь приглашениями через доверенный канал. Каждый добавляет код другого, затем сверяет код безопасности.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {NavigationLink("Проверка шифрования") {SecurityView()}}
            }.navigationTitle("Начать общение").navigationBarTitleDisplayMode(.inline)
        .onAppear {serverAddress=chat.state.server;accessKey=chat.relayAccessKey}
        .onChange(of:chat.state.server) {_,value in serverAddress=value}
    }
    private func configure() async {
        let oldKey=chat.state.relayAccessKey
        chat.state.relayAccessKey=accessKey.trimmingCharacters(in:.whitespacesAndNewlines)
        await chat.changeServer(serverAddress)
        if !chat.error.isEmpty {chat.state.relayAccessKey=oldKey}
    }
}
struct SecurityView: View {
    @AppStorage("palette") private var palette = Palette.ocean
    private var accent: Color { palette.color }
    @EnvironmentObject var chat: Chat
    var body: some View {
        Form {
            Section {Label("Сквозное шифрование",systemImage:"lock.shield.fill").foregroundStyle(accent);Text("Для каждого диалога выводится отдельный ключ X25519/HKDF. Сообщения и вложения защищены ChaCha20-Poly1305 до отправки. Проверка ключа контакта запрещает тихую подмену. История и список контактов синхронизируются зашифрованными.").font(.subheadline)}
            if chat.state.peer != nil {
                Section("Код безопасности") {Text(chat.fingerprint).font(.system(.body,design:.monospaced)).textSelection(.enabled);Text("Сверьте весь код на обоих телефонах лично или голосом. Он должен полностью совпасть.").font(.caption).foregroundStyle(.secondary)}
            }
            Section("Ограничения прототипа") {Text("Сервер видит метаданные доставки. Нет Double Ratchet, forward secrecy и независимого аудита. Не используйте прототип там, где нужна проверенная защита высокого уровня.").font(.caption).foregroundStyle(.secondary)}
        }.navigationTitle("Конфиденциальность").navigationBarTitleDisplayMode(.inline)
    }
}

func chatColor(_ hex:String) -> Color {
    let value=UInt64(hex.replacingOccurrences(of:"#",with:""),radix:16) ?? 0x101b2c
    return Color(red:Double((value>>16)&255)/255,green:Double((value>>8)&255)/255,blue:Double(value&255)/255)
}
func chatHex(_ color:Color) -> String {
    var r:CGFloat=0,g:CGFloat=0,b:CGFloat=0,a:CGFloat=0;UIColor(color).getRed(&r,green:&g,blue:&b,alpha:&a)
    return String(format:"#%02x%02x%02x",Int(r*255),Int(g*255),Int(b*255))
}
struct ChatStyleView: View {
    @EnvironmentObject var chat:Chat
    @Environment(\.dismiss) private var dismiss
    @SwiftUI.State private var style=ChatStyle()
    @SwiftUI.State private var wallpaperSelection:PhotosPickerItem?
    var body:some View {
        NavigationStack {Form {
            PhotosPicker(selection:$wallpaperSelection,matching:.images) {Text("Фоновое изображение")}
            Button("Убрать изображение") {style.wallpaper=nil}
            ColorPicker("Фон",selection:Binding(get:{chatColor(style.background)},set:{style.background=chatHex($0)}))
            ColorPicker("Свои сообщения",selection:Binding(get:{chatColor(style.bubble)},set:{style.bubble=chatHex($0)}))
            Slider(value:$style.font,in:14...26,step:1) {Text("Размер текста")}
            Text("Размер текста: \(Int(style.font))")
            Text("Так будет выглядеть сообщение").font(.system(size:style.font)).padding().background(chatColor(style.bubble),in:RoundedRectangle(cornerRadius:style.radius))
            Slider(value:$style.radius,in:0...28) {Text("Скругление")}
            Button("Сохранить") {if let id=chat.state.peer?.id {if chat.state.chatStyles==nil {chat.state.chatStyles=[:]};chat.state.chatStyles?[id]=style;chat.persist()};dismiss()}
        }.navigationTitle("Оформление чата").onChange(of:wallpaperSelection) {_,item in Task {if let data=try? await item?.loadTransferable(type:Data.self),data.count<=3*1024*1024,UIImage(data:data) != nil {style.wallpaper=data}else{chat.error="Выберите изображение до 3 МБ"}}}.onAppear {if let id=chat.state.peer?.id {style=chat.state.chatStyles?[id] ?? ChatStyle()}}}
    }
}
struct PremiumView:View {
    @EnvironmentObject var chat:Chat
    @SwiftUI.State private var tag=""
    @SwiftUI.State private var badge="star"
    var body:some View {Form {
        Text(chat.premium?.premium==true ? "Premium активен ★":"stupidchat Premium")
        Button("Купить — в разработке") {}.disabled(true)
        if chat.premium?.premium==true {
            Picker("Анимированный значок",selection:$badge) {Text("Звезда").tag("star");Text("Искра").tag("spark");Text("Орбита").tag("orbit")}
            Button("Сохранить значок") {Task {if let account=chat.state.account {do {chat.premium=try await chat.request("subscription/"+account.id,body:JSONEncoder().encode(["badge":badge]))} catch {chat.error=error.localizedDescription}}}}
        }
        if chat.premium?.owner==true {
            Text("Владелец · бесплатная выдача")
            TextField("@логин",text:$tag).textInputAutocapitalization(.never)
            Button("Выдать Premium на 30 дней") {Task {if let account=chat.state.account {do {let payload=GrantPremium(username:tag,days:30);let _:Chat.OK=try await chat.request("grantpremium/"+account.id,body:JSONEncoder().encode(payload));tag=""} catch {chat.error=error.localizedDescription}}}}
        }
    }.navigationTitle("Premium").task {if let account=chat.state.account {do {chat.premium=try await chat.request("subscription/"+account.id);badge=chat.premium?.badge ?? "star"} catch {chat.error=error.localizedDescription}}}}
}
struct GrantPremium:Encodable {let username:String;let days:Int}

struct PremiumBadge:View {
    let kind:String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @SwiftUI.State private var animate=false
    var body:some View {
        Image(systemName:kind=="orbit" ? "sparkles":kind=="spark" ? "sparkle":"star.fill")
            .foregroundStyle(.purple).scaleEffect(animate ? 1.12:1).rotationEffect(.degrees(animate ? 8: -8))
            .accessibilityLabel("Premium").onAppear {if !reduceMotion {withAnimation(.easeInOut(duration:1.6).repeatForever(autoreverses:true)) {animate=true}}}
    }
}

struct NamePromptView: View {
    @EnvironmentObject var chat:Chat
    @Environment(\.dismiss) private var dismiss
    @SwiftUI.State private var name=""
    var body:some View {NavigationStack {Form {
        Section {Text("Не хочешь установить имя? Пока вместо него отображается @"+(chat.state.username ?? "логин")+".");TextField("Твоё имя",text:$name).textContentType(.name)}
        Button("Сохранить имя") {chat.state.profile.name=String(name.trimmingCharacters(in:.whitespacesAndNewlines).prefix(64));chat.persist();Task {await chat.publishProfileIfNeeded(force:true)};dismiss()}.disabled(name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
        Button("Позже") {dismiss()}
    }.navigationTitle("Как к тебе обращаться?")}.presentationDetents([.medium,.large])}
}
