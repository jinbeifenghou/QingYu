import AppKit
let all=installed()
print("inventory",all.count,"user",all.filter{!$0.system}.count)
for a in all where ["com.google.Chrome","com.microsoft.VSCode","com.openai.chat"].contains(a.key) {print(a.key,scan(a,peers:all).map{$0.kind.title})}
let uuid=UUID().uuidString
let temp=fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(uuid)
let key="local.test."+uuid
let appURL=temp.appendingPathComponent(uuid+".app")
func directory(_ u:URL) throws {try fm.createDirectory(at:u,withIntermediateDirectories:true)}
try directory(appURL.appendingPathComponent("Contents"))
defer {try? fm.removeItem(at:temp)}
try PropertyListSerialization.data(fromPropertyList:["CFBundleIdentifier":key],format:.xml,options:0).write(to:appURL.appendingPathComponent("Contents/Info.plist"))
let a=Program(appURL)!
for path in ["Caches/"+key,"Containers/"+key+"/Data/Library/Caches","Application Support/"+key,"Caches/"+key+".extra"] {try directory(temp.appendingPathComponent(path))}
try directory(temp.appendingPathComponent("Logs"))
try fm.createSymbolicLink(at:temp.appendingPathComponent("Logs/"+key),withDestinationURL:temp)
let found=scan(a,peers:[],root:temp)
print("fixture",found.map{$0.kind.title})
precondition(found.count==5)
let m=Model()
m.current=a;m.entries=found;m.quick(false)
precondition(m.chosen.count==2)
m.quick(true)
precondition(m.chosen.count==4 && m.chosen.contains{$0.kind == .container})
precondition(validate(a,[found[0]],trashed:false,peers:[]))
// Exercise protected app handling without sending Apple events or changing installed apps.
func testProtectedRemoval() throws {
    let userApps=home.appendingPathComponent("Applications")
    try directory(userApps)
    let folder=userApps.appendingPathComponent(".QingYuTest-"+uuid)
    let target=folder.appendingPathComponent("Test '"+uuid+".app")
    try directory(target.appendingPathComponent("Contents"))
    defer { _=chmod(folder.path,0o700);try? fm.removeItem(at:folder) }
    try fm.copyItem(at:appURL.appendingPathComponent("Contents/Info.plist"),to:target.appendingPathComponent("Contents/Info.plist"))
    let program=Program(target)!
    let entry=scan(program,peers:[],root:temp).first{$0.kind == .app}!
    let denied=CocoaError(.fileWriteNoPermission)
    do {
        try Removal.move(entry,app:program,direct:{_ in throw denied},finder:{_,_ in throw RemovalProblem.cancelled})
        fatalError("ignored cancellation")
    } catch RemovalProblem.cancelled {}
    let cache=found.first{$0.kind == .cache}!
    do {
        try Removal.move(cache,app:program,direct:{_ in throw denied},finder:{_,_ in fatalError("forwarded user data to Finder")})
        fatalError("ignored denied data access")
    } catch {precondition(Removal.permissionError(error))}
    precondition(chmod(folder.path,0o555)==0 && Removal.needsFinder(entry))
    do {
        try Removal.move(entry,app:program,direct:{_ in fatalError()},finder:{_,_ in })
        fatalError("accepted unverified move")
    } catch RemovalProblem.unconfirmed {}
    precondition(identity(cache.url)==cache.token && identity(target)==entry.token)
    precondition(chmod(folder.path,0o700)==0)
    let simulateMove:(URL,URL)throws->Void = { source,dir in
        try fm.moveItem(at:source,to:dir.appendingPathComponent(source.lastPathComponent))
    }
    do {
        try Removal.stagedTrash(program,relocate:simulateMove,trash:{_ in throw denied})
        fatalError("failed to keep recovery copy")
    } catch RemovalProblem.staged(let saved) {
        precondition(identity(saved)==program.token && identity(cache.url)==cache.token)
        try fm.moveItem(at:saved,to:target)
        try fm.removeItem(at:saved.deletingLastPathComponent())
    }
    let realFinder=ProcessInfo.processInfo.environment["QINGYU_TEST_FINDER"]=="1"
    try Removal.move(entry,app:program,direct:{_ in throw denied},finder:realFinder ? Removal.finderMove:simulateMove)
    defer {if let u=program.moved,inTrash(u),identity(u)==program.token {try? fm.removeItem(at:u)}}
    print("Staged test with real Finder:",realFinder)
    precondition(wasTrashed(program))
    print("PASS protected folder, permission fallback, cancellation, identity and data isolation")
}
try testProtectedRemoval()
let moved=temp.appendingPathComponent("new.app")
try fm.moveItem(at:appURL,to:moved)
precondition(!wasTrashed(a) && !validate(a,[found[0]],trashed:false,peers:[]))
try fm.moveItem(at:moved,to:appURL)
var trash:NSURL?
try fm.trashItem(at:appURL,resultingItemURL:&trash)
defer {if let u=trash as URL?,identity(u)==a.token {try? fm.removeItem(at:u)}}
print("trash detection",wasTrashed(a),"file ref",a.moved != nil)
if !wasTrashed(a){exit(2)}
print("PASS")
