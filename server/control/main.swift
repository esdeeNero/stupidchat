import Cocoa
import Foundation
final class Controller: NSObject, NSApplicationDelegate {
 var window:NSWindow!; var status:NSTextField!; var detail:NSTextField!; var busy=false
 let target="gui/\(getuid())/app.stupidchat.relay"
 let service=NSHomeDirectory()+"/Library/LaunchAgents/app.stupidchat.relay.plist"
 func run(_ args:[String])->Int32 {let p=Process();p.executableURL=URL(fileURLWithPath:"/bin/launchctl");p.arguments=args;p.standardOutput=FileHandle.nullDevice;p.standardError=FileHandle.nullDevice;do{try p.run();p.waitUntilExit();return p.terminationStatus}catch{return -1}}
 func applicationDidFinishLaunching(_ notification:Notification){
 window=NSWindow(contentRect:NSRect(x:0,y:0,width:440,height:270),styleMask:[.titled,.closable,.miniaturizable],backing:.buffered,defer:false);window.title="stupidchat server";window.center()
 let stack=NSStackView();stack.orientation = .vertical;stack.spacing=18;stack.edgeInsets=NSEdgeInsets(top:28,left:24,bottom:24,right:24);stack.translatesAutoresizingMaskIntoConstraints=false
 status=NSTextField(labelWithString:"Проверка…");status.font = .systemFont(ofSize:23,weight:.semibold);stack.addArrangedSubview(status)
 detail=NSTextField(wrappingLabelWithString:"");detail.alignment = .center;detail.textColor = .secondaryLabelColor;stack.addArrangedSubview(detail)
 let row=NSStackView();row.spacing=12
 for (title,action) in [("Включить",#selector(start)),("Выключить",#selector(stop)),("Логи",#selector(logs))]{let b=NSButton(title:title,target:self,action:action);b.bezelStyle = .rounded;row.addArrangedSubview(b)}
 stack.addArrangedSubview(row);let note=NSTextField(wrappingLabelWithString:"Закрытие окна не выключает сервер.\nДля работы Mac должен быть включён и подключён к интернету.");note.alignment = .center;note.font = .systemFont(ofSize:11);note.textColor = .secondaryLabelColor;stack.addArrangedSubview(note)
 window.contentView!.addSubview(stack);NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo:window.contentView!.leadingAnchor),stack.trailingAnchor.constraint(equalTo:window.contentView!.trailingAnchor),stack.topAnchor.constraint(equalTo:window.contentView!.topAnchor)])
 window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true);refresh();Timer.scheduledTimer(withTimeInterval:5,repeats:true){_ in self.refresh()}
 }
 func runtime()->URL? {guard let data=FileManager.default.contents(atPath:service),let plist=(try? PropertyListSerialization.propertyList(from:data,format:nil)) as? [String:Any],let args=plist["ProgramArguments"] as? [String],let i=args.firstIndex(of:"--runtime"),i+1<args.count else{return nil};return URL(fileURLWithPath:args[i+1])}
 func refresh(){guard !busy else{return};busy=true;DispatchQueue.global().async {let running=self.run(["print",self.target])==0;var online=false
 if running,let runtime=self.runtime(),let data=try? Data(contentsOf:runtime.appendingPathComponent("connection.json")),let json=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],let url=json["url"] as? String,let health=URL(string:url+"/health") {let sem=DispatchSemaphore(value:0);var request=URLRequest(url:health,timeoutInterval:8);request.cachePolicy = .reloadIgnoringLocalCacheData;request.setValue("true",forHTTPHeaderField:"serveo-skip-browser-warning");URLSession.shared.dataTask(with:request){data,response,error in if let data=data,let j=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any]{online=j["ok"] as? Bool == true};sem.signal()}.resume();_ = sem.wait(timeout:.now()+9)}
 let available=online;DispatchQueue.main.async{self.busy=false;self.status.stringValue = running ? (available ? "● Сервер доступен" : "◌ Подключение…") : "○ Сервер выключен";self.detail.stringValue = running ? (available ? "Доступен через интернет" : "Служба работает. Проверяем внешний адрес.") : "Нажми «Включить», чтобы принимать сообщения."}}
 }
 func change(_ args:[String]){guard !busy else{return};busy=true;status.stringValue="Подождите…";DispatchQueue.global().async{let code=self.run(args);DispatchQueue.main.async{self.busy=false;if code != 0 {let alert=NSAlert();alert.messageText="Не удалось изменить состояние сервера";alert.informativeText="Проверь логи службы и повтори попытку.";alert.runModal()};self.refresh()}}}
 @objc func start(){if run(["print",target])==0{refresh();return};change(["bootstrap","gui/\(getuid())",service])}
 @objc func stop(){if run(["print",target]) != 0{refresh();return};change(["bootout",target])}
 @objc func logs(){if let path=runtime()?.appendingPathComponent("service.log"){NSWorkspace.shared.open(path)}}
 func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {true}
}
let app=NSApplication.shared;let delegate=Controller();app.delegate=delegate;app.setActivationPolicy(.regular);app.run()
