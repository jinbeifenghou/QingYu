import SwiftUI

func wasTrashed(_ a:Program)->Bool {
    if let u=a.moved, inTrash(u), identity(u)==a.token {return true}
    let dir=home.appendingPathComponent(".Trash")
    return identity(dir.appendingPathComponent(a.url.lastPathComponent))==a.token
}
func validate(_ a:Program, _ items:[Entry], trashed:Bool, peers:[Program]) -> Bool {
    guard !a.system, !items.isEmpty, trashed ? (wasTrashed(a) && !fm.fileExists(atPath:a.id)) : Program(a.url)?.token==a.token && Program(a.url)?.key==a.key else {return false}
    let fresh=scan(a,peers:peers,trashed:trashed)
    return items.allSatisfy { item in
        !item.locked && !items.contains{item.overlaps($0.id)} &&
        fresh.contains{$0.id==item.id && $0.kind==item.kind && $0.token==item.token}
    }
}

enum RemovalProblem: LocalizedError {
    case changed, cancelled, denied, blocked, unconfirmed
    var errorDescription:String? {
        switch self {
        case .changed: return "项目已变化或应用正在运行，请退出应用并重新扫描。"
        case .cancelled: return "已取消访达操作，未清理关联数据。"
        case .denied: return "未获准控制访达。可在「系统设置 → 隐私与安全性 → 自动化」中允许轻驭控制访达，或在访达中手动移到废纸篓。"
        case .blocked: return "访达未能移动应用。请在访达中按 ⌘⌫，根据系统提示授权，或使用厂商卸载程序。"
        case .unconfirmed: return "无法确认原应用已进入废纸篓，已保留关联数据。请检查访达中的应用和废纸篓。"
        }
    }
}

enum Removal {
    static func needsFinder(_ e:Entry)->Bool {
        e.kind == .app && !fm.isDeletableFile(atPath:e.id)
    }
    static func permissionError(_ error:Error)->Bool {
        let err=error as NSError
        if err.domain==NSCocoaErrorDomain && [NSFileReadNoPermissionError,NSFileWriteNoPermissionError].contains(err.code) {return true}
        if err.domain==NSPOSIXErrorDomain && [Int(EACCES),Int(EPERM)].contains(err.code) {return true}
        return (err.userInfo[NSUnderlyingErrorKey] as? Error).map(permissionError) ?? false
    }
    // Pass the path as an argument, never as script source. Finder owns any authentication.
    static let script="""
    on run argv
        set targetApp to (POSIX file (item 1 of argv)) as alias
        try
            tell application id "com.apple.finder"
                activate
                delete targetApp
            end tell
            return 0
        on error errText number errNum
            return errNum
        end try
    end run
    """
    static func finderTrash(_ url:URL)throws {
        let proc=Process(), output=Pipe()
        proc.executableURL=URL(fileURLWithPath:"/usr/bin/osascript")
        proc.arguments=["-e",script,"--",url.path]
        proc.standardOutput=output
        proc.standardError=FileHandle.nullDevice
        try proc.run()
        let data=output.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus==0 else {throw RemovalProblem.blocked}
        switch String(decoding:data,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines) {
        case "0":return
        case "-128":throw RemovalProblem.cancelled
        case "-1743","-1744":throw RemovalProblem.denied
        default:throw RemovalProblem.blocked
        }
    }
    static func move(_ e:Entry,app:Program,
                     direct:(URL)throws->Void={try fm.trashItem(at:$0,resultingItemURL:nil)},
                     finder:(URL)throws->Void=finderTrash)throws {
        guard !e.locked,identity(e.url)==e.token,e.url.resolvingSymlinksInPath().path==e.id else {throw RemovalProblem.changed}
        if !needsFinder(e) {
            do {try direct(e.url);return}
            catch {guard e.kind == .app,permissionError(error) else {throw error}}
        }
        guard !app.system,e.id==app.id,e.token==app.token,e.url.pathExtension.lowercased()=="app",
              e.id.hasPrefix("/Applications/") || e.id.hasPrefix(home.appendingPathComponent("Applications").path+"/"),
              let current=Program(e.url),current.token==app.token,current.key==app.key,
              e.url.resolvingSymlinksInPath().path==e.id,
              NSRunningApplication.runningApplications(withBundleIdentifier:app.key).isEmpty else {throw RemovalProblem.changed}
        try finder(e.url)
        guard !fm.fileExists(atPath:e.id),wasTrashed(app) else {throw RemovalProblem.unconfirmed}
    }
}

final class Model:ObservableObject {
    @Published var apps=[Program]()
    @Published var remains=[Program]()
    @Published var metadata=[String:AppInfo]()
    @Published var current:Program?
    @Published var entries=[Entry]()
    @Published var selected=Set<String>()
    @Published var sizes=[String:Int64]()
    @Published var filter=0
    @Published var query=""
    @Published var loading=false
    @Published var scanning=false
    @Published var busy=false
    @Published var updating=false
    @Published var review=false
    @Published var trashed=false
    @Published var watching = !UserDefaults.standard.bool(forKey:"off") {
        didSet { UserDefaults.standard.set(!watching,forKey:"off"); if !watching {pending=[]} }
    }
    var pending=[Program]()
    var front:()->Void={}
    private var task:BlockOperation?
    private var revision=UUID()
    private var polling=false
    private var tick=0
    private var prompting=false
    var visible:[Program] {
        apps.filter{(filter==0 || (filter==1 ? !$0.system : $0.system)) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.key.localizedCaseInsensitiveContains(query))}
    }
    var chosen:[Entry] {entries.filter{selected.contains($0.id)}}
    var total:String {
        let n=chosen.compactMap{sizes[$0.id]}.filter{$0>=0}
        return (n.count<selected.count ? "≥ " : "") + bytes(n.reduce(0,+))
    }
    func refresh(reset:Bool=false) {
        guard !updating && !loading && !busy else {return}
        loading=true
        DispatchQueue.global(qos:.utility).async {
            let found=installed()
            DispatchQueue.main.async {
                self.loading=false
                guard !self.updating && !self.busy && !self.review else {return}
                if self.watching {
                    for old in self.apps where !old.system && !found.contains(where:{$0.id==old.id}) && wasTrashed(old) {self.enqueue(old)}
                }
                self.apps=found
                self.index(found,reset:reset)
                if self.trashed && !reset, let a=self.current,wasTrashed(a),!found.contains(where:{$0.id==a.id}) {return}
                let match=found.first{$0.id==self.current?.id}
                if reset || match?.token != self.current?.token || self.current==nil {
                    self.open(match)
                }
            }
        }
    }
    func syncFilter() {
        guard !trashed && !busy && !review else {return}
        if !visible.contains(where:{$0.id==current?.id}) {open(visible.first)}
    }
    func open(_ app:Program?,removed:Bool=false,selectAll:Bool=false) {
        revision=UUID()
        task?.cancel()
        current=app;trashed=removed;selected=[];sizes=[:];entries=[];scanning=false
        guard let a=app else {return}
        scanning=true
        let rev=UUID(), list=apps
        revision=rev
        let op=BlockOperation()
        op.addExecutionBlock { [weak op] in
            let items=scan(a,peers:list,trashed:removed)
            DispatchQueue.main.async {
                guard self.revision==rev else {return}
                self.entries=items;self.scanning=false
                if selectAll && !a.system {self.quick(true)}
            }
            for e in items.reversed() {
                if op?.isCancelled != false {return}
                let n=measure(e.url){op?.isCancelled != false} ?? -1
                DispatchQueue.main.async {if self.revision==rev {self.sizes[e.id]=n}}
            }
        }
        task=op
        DispatchQueue.global(qos:.utility).async {op.start()}
    }
    func toggle(_ item:Entry) {
        if selected.remove(item.id)==nil {
            selected=selected.filter{!item.overlaps($0)}
            selected.insert(item.id)
        }
    }
    func quick(_ deep:Bool) {
        selected=[]
        for e in entries.sorted(by:{$0.id.count > $1.id.count}) where !e.locked && !e.note.hasPrefix("仅按名称") {
            if deep || (e.kind.low && current?.key != "com.spotify.client") {toggle(e)}
        }
    }
    func enqueue(_ a:Program) {
        if !remains.contains(where:{$0.token==a.token}) {remains.append(a)}
        if !pending.contains(where:{$0.token==a.token}) {pending.append(a)}
    }
    func poll() {
        guard !updating && watching && !busy && !review && !prompting && !polling && !loading else {return}
        if !pending.isEmpty && !trashed {
            let a=pending.removeFirst()
            guard wasTrashed(a),!fm.fileExists(atPath:a.id) else {return}
            prompting=true
            let alert=NSAlert()
            alert.messageText="要深度卸载「\(a.name)」吗？"
            alert.informativeText="应用已移到废纸篓。你可以逐项查看并选择要清理的数据，或保留全部数据。"
            if let u=a.moved {alert.icon=NSWorkspace.shared.icon(forFile:u.path)}
            alert.addButton(withTitle:"查看并选择数据")
            alert.addButton(withTitle:"保留数据").keyEquivalent="\u{1b}"
            NSApp.activate(ignoringOtherApps:true)
            if alert.runModal() == .alertFirstButtonReturn {
                front();open(a,removed:true)
            }
            prompting=false
            return
        }
        tick+=1
        if tick%20==0 {refresh();return}
        let list=apps.filter{!$0.system}
        polling=true
        DispatchQueue.global(qos:.utility).async {
            let missing=list.filter{!fm.fileExists(atPath:$0.id)}
            let trash=missing.filter(wasTrashed)
            DispatchQueue.main.async {
                self.polling=false
                guard !self.updating && !self.busy && self.watching && !self.review else {return}
                for a in trash where self.apps.contains(where:{$0.token==a.token}) {self.enqueue(a)}
                if !missing.isEmpty {self.refresh()}
            }
        }
    }
    func report(_ title:String,_ message:String) {
        let alert=NSAlert();alert.messageText=title;alert.informativeText=message
        alert.addButton(withTitle:"好");alert.runModal()
    }
    func execute() {
        guard !updating,let a=current,!busy else {return}
        let items=chosen,removed=trashed
        review=false;busy=true;task?.cancel()
        DispatchQueue.global(qos:.userInitiated).async {
            let ok=validate(a,items,trashed:removed,peers:installed())
            DispatchQueue.main.async {
                guard ok,NSRunningApplication.runningApplications(withBundleIdentifier:a.key).isEmpty else {
                    self.busy=false
                    self.report("未移动任何文件",ok ? "请先退出「\(a.name)」，再重试。":"应用或数据位置已变化，请刷新后重新选择。")
                    self.refresh(reset:true);return
                }
                DispatchQueue.global(qos:.userInitiated).async {
                    var done=0, errors=[String]()
                    // Process the bundle first, even if the review list changes its order.
                    for e in items.sorted(by:{$0.kind.rawValue<$1.kind.rawValue}) {
                        do {
                            try Removal.move(e,app:a)
                            done+=1
                        } catch {
                            let message=Removal.permissionError(error) ? "当前账号没有移动该项目的权限。" : error.localizedDescription
                            errors.append(short(e.url)+"\n"+message)
                            if e.kind == .app {break}
                        }
                    }
                    self.finishRemoval(a,items,done,errors)
                }
            }
        }
    }
    private func finishRemoval(_ a:Program,_ items:[Entry],_ done:Int,_ errors:[String]) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps:true)
            if done==0 && items.contains(where:{$0.kind == .app}) {
                self.busy=false
                let alert=NSAlert()
                alert.messageText="未完成卸载，已保留关联数据"
                alert.informativeText=errors.joined(separator:"\n")
                alert.addButton(withTitle:"好")
                if identity(a.url)==a.token {alert.addButton(withTitle:"在访达中显示")}
                if alert.runModal() == .alertSecondButtonReturn {
                    NSWorkspace.shared.activateFileViewerSelecting([a.url])
                }
                return
            }
            if items.contains(where:{$0.kind == .app}) && done>0 {
                self.apps.removeAll{$0.token==a.token};self.pending.removeAll{$0.token==a.token}
            }
            self.selected=[];self.busy=false
            self.report("已移到废纸篓 \(done) / \(items.count) 项",errors.isEmpty ? "清空废纸篓后才会释放空间。":errors.joined(separator:"\n"))
            self.refresh(reset:true)
        }
    }
}
