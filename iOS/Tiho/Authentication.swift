import SwiftUI
import CryptoKit
import CommonCrypto

struct LoginReply: Decodable {
    let id: String
    let token: String
    let username: String
    let vault: String
}
struct IdentityVault: Codable {
    let identity: Data
    let name: String
    var peer: Invite?
}
enum PasswordVault {
    static func key(_ password: String, salt: Data) throws -> SymmetricKey {
        let passwordBytes=Array(password.utf8)
        var output=[UInt8](repeating:0,count:32)
        let status=passwordBytes.withUnsafeBytes { secret in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                    secret.baseAddress!.assumingMemoryBound(to:Int8.self),passwordBytes.count,
                    saltBytes.baseAddress!.assumingMemoryBound(to:UInt8.self),salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),600_000,&output,32)
            }
        }
        guard status==kCCSuccess else {throw URLError(.cannotDecodeContentData)}
        return SymmetricKey(data:output)
    }
    static func seal(_ data: Data, password: String) throws -> String {
        let salt=SymmetricKey(size:.bits128).withUnsafeBytes {Data($0)}
        let encrypted=try AES.GCM.seal(data,using:key(password,salt:salt),authenticating:Data("stupidchat-vault-v1".utf8)).combined!
        return (salt+encrypted).base64EncodedString()
    }
    static func open(_ value: String, password: String) throws -> Data {
        guard let data=Data(base64Encoded:value),data.count>44 else {throw URLError(.cannotDecodeContentData)}
        return try AES.GCM.open(AES.GCM.SealedBox(combined:data.dropFirst(16)),using:key(password,salt:Data(data.prefix(16))),authenticating:Data("stupidchat-vault-v1".utf8))
    }
}
struct AuthenticationView: View {
    @EnvironmentObject var chat: Chat
    @Environment(\.dismiss) private var dismiss
    @SwiftUI.State private var signup=false
    @SwiftUI.State private var username=""
    @SwiftUI.State private var password=""
    @SwiftUI.State private var confirmation=""
    @SwiftUI.State private var validation=""
    @SwiftUI.State private var legacyCount=0
    @SwiftUI.State private var restoreLegacy=true
    var body: some View {
        Form {
            Section {
                Picker("Действие",selection:$signup) {Text("Вход").tag(false);Text("Регистрация").tag(true)}.pickerStyle(.segmented)
                TextField("Логин",text:$username).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Пароль · от 12 символов",text:$password).textContentType(signup ? .newPassword:.password)
                if signup {SecureField("Повторите пароль",text:$confirmation).textContentType(.newPassword)}
                Button(signup ? "Зарегистрироваться":"Войти") {
                    let name=username.trimmingCharacters(in:.whitespacesAndNewlines)
                    guard name.range(of:"^[A-Za-z0-9_]{3,32}$",options:.regularExpression) != nil else {validation="Логин должен содержать 3–32 латинских буквы, цифры или _.";return}
                    guard (12...128).contains(password.count) else {validation="Введите пароль от 12 до 128 символов. Сейчас: "+String(password.count)+".";return}
                    guard !signup || password==confirmation else {validation="Пароли не совпадают. Проверьте повтор пароля.";return}
                    validation=""
                    Task {
                        if await chat.authenticate(username:username,password:password,signup:signup,recoverLegacy:restoreLegacy && legacyCount>0) {
                            password="";confirmation="";dismiss()
                        }
                    }
                }.disabled(chat.busy).buttonStyle(.borderedProminent)
                Text("Логин: 3–32 латинских буквы, цифры или _. Пароль: 12–128 символов.").font(.caption).foregroundStyle(.secondary)
                if !validation.isEmpty {Text(validation).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("authValidation")}
                if chat.busy {ProgressView("Подключаемся…")}

            }
            if legacyCount>0 {
                Section("Найдена прежняя переписка") {
                    Toggle("Привязать прежнюю переписку при входе",isOn:$restoreLegacy)
                    Text("Сообщений на этом устройстве: "+String(legacyCount)+". При входе прежний адрес и ключ будут привязаны к вашему логину.").font(.footnote)
                }
            }
            if legacyCount==0 {Text("Восстановление недоступно: на этом устройстве нет прежней переписки с отправленными сообщениями. Для общего профиля и истории используйте обычный вход.").font(.footnote).foregroundStyle(.secondary)}
            Section {
                Text("Аккаунт хранится на сервере вашего Mac. Пароль защищает зашифрованную копию ключа для входа на новом устройстве. Сброс забытого пароля пока недоступен.").font(.footnote)
                NavigationLink("Подключение к серверу") {ConnectionView()}
            }
        }.navigationTitle("Аккаунт stupidchat").onAppear {legacyCount=chat.legacyMessageCount;username=chat.state.username ?? ""}
    }
}
