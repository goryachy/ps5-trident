import SwiftUI
import AppKit
import Darwin
import Foundation
import CoreText

// MARK: - Shell helper

@discardableResult
func runCmd(_ launch: String, _ args: [String], cwd: String? = nil) -> (code: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: launch)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: d, encoding: .utf8) ?? "")
}

extension String { var t: String { trimmingCharacters(in: .whitespacesAndNewlines) } }

// MARK: - Network helpers (POSIX sockets, blocking with timeout)

enum Net {
    static func connect(_ host: String, _ port: UInt16, timeout: Double) -> Int32? {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC,
                             ai_socktype: SOCK_STREAM, ai_protocol: IPPROTO_TCP,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>? = nil
        if getaddrinfo(host, String(port), &hints, &res) != 0 { return nil }
        defer { if res != nil { freeaddrinfo(res) } }
        var ai = res
        while let info = ai {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                let flags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                let rc = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                if rc == 0 { _ = fcntl(fd, F_SETFL, flags); return fd }
                if errno == EINPROGRESS {
                    var wset = fd_set(); fdZero(&wset); fdSet(fd, &wset)
                    var tv = timeval(tv_sec: Int(timeout),
                                     tv_usec: __darwin_suseconds_t((timeout - Double(Int(timeout))) * 1_000_000))
                    let sel = select(fd + 1, nil, &wset, nil, &tv)
                    if sel > 0 {
                        var err: Int32 = 0; var len = socklen_t(MemoryLayout<Int32>.size)
                        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
                        if err == 0 { _ = fcntl(fd, F_SETFL, flags); return fd }
                    }
                }
                close(fd)
            }
            ai = info.pointee.ai_next
        }
        return nil
    }

    static func probe(_ host: String, _ port: UInt16, timeout: Double = 0.4) -> Bool {
        if let fd = connect(host, port, timeout: timeout) { close(fd); return true }
        return false
    }

    static func sendAll(_ fd: Int32, _ data: Data) -> Int {
        var total = 0; let n = data.count
        return data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            while total < n {
                let sent = send(fd, base.advanced(by: total), n - total, 0)
                if sent <= 0 { if errno == EINTR { continue }; return -1 }
                total += sent
            }
            return total
        }
    }

    static func fdZero(_ set: inout fd_set) {
        set.fds_bits = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
    }
    static func fdSet(_ fd: Int32, _ set: inout fd_set) {
        let io = Int(fd) / 32, bo = Int(fd) % 32, mask = Int32(1 << bo)
        withUnsafeMutablePointer(to: &set.fds_bits) { p in
            p.withMemoryRebound(to: Int32.self, capacity: 32) { $0[io] |= mask }
        }
    }

    // Локальный IPv4 Mac'а через UDP-сокет: connect() к маршрутизируемому адресу только
    // выбирает исходящий интерфейс и НЕ отправляет пакетов, затем getsockname() даёт наш адрес.
    // Без getifaddrs/freeifaddrs — чтобы исключить падение из-за некорректного освобождения памяти.
    static func localIPv4() -> String? {
        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { return nil }
        defer { Darwin.close(sock) }

        var dst = sockaddr_in()
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = in_port_t(9).bigEndian          // discard-порт, трафик не идёт
        guard inet_pton(AF_INET, "192.0.2.1", &dst.sin_addr) == 1 else { return nil }  // TEST-NET-1, маршрут по умолчанию
        let connected = withUnsafePointer(to: &dst) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }

        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(sock, $0, &len)
            }
        }
        guard got == 0 else { return nil }

        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &local.sin_addr, &buf, socklen_t(buf.count)) != nil else { return nil }
        let ip = String(cString: buf)
        return ip == "0.0.0.0" ? nil : ip
    }
}

// MARK: - Model

struct BackupItem: Identifiable, Hashable { let id: String; let label: String; let path: String }
// Одна версия payload-а из истории git (или единственная «текущая» для файла вне git).
struct PayloadVersion: Identifiable, Hashable {
    let id: String        // "<groupId>@<sha>" — sha пуст для текущей версии
    let sha: String       // "" = текущая (файл на диске / последний коммит)
    let date: String      // "2024-06-01" или ""
    let subject: String   // сообщение коммита
    let isHead: Bool      // самая свежая версия
}

// Группа: один payload-файл со своей историей версий (из git того источника, где он лежит).
struct PayloadGroup: Identifiable, Hashable {
    let id: String        // стабильный ключ ("jail::…", "src:<имя>::…", "custom::<путь>")
    let file: String      // имя файла
    let fw: String        // метка прошивки, вытащенная из имени
    let origin: String    // источник (имя репо / «папка джейла» / «свой»)
    let custom: Bool      // добавлен вручную — истории нет, можно убрать из списка
    let gitRoot: String   // клон git для истории ("" если файл не в git)
    let relPath: String   // путь файла относительно gitRoot ("" если не git)
    let headPath: String  // абсолютный путь текущего файла на диске
    let headSize: Int
    let isNew: Bool
    var releaseRepo: String = ""  // "owner/repo" — payload из GitHub Releases (версии = релизы); "" = обычный файл из git-дерева
}

// Источник ELF: любой git-репозиторий с готовыми .elf, добавленный пользователем.
struct ElfSource: Identifiable, Hashable, Codable {
    var id: String
    var name: String   // имя папки/репо
    var url: String    // git-URL
    var fw: String     // метка прошивки, указанная пользователем (например «14.00»)
    var builtin: Bool? = nil      // предустановленный источник (добавлен приложением, не пользователем)
    var releaseOnly: Bool? = nil  // .elf только в релизах → не клонируем репо, тянем лишь релизы
    var directURL: String? = nil  // прямой raw-URL одного payload (закреплён на коммите) — не релиз и не клон
    var directTag: String? = nil  // метка версии для directURL (напр. "retail-fallback")
}

// Предустановленные источники: проверенные репо сцены с готовыми .elf под 14.xx.
// Пополняются нами по мере выхода новых. Пользователь может удалить любой — повторно не добавляем.
let BUILTIN_SOURCES: [ElfSource] = [
    ElfSource(id: "builtin-pldmgr", name: "ps5-payload-manager",
              url: "https://github.com/itsPLK/ps5-payload-manager", fw: "HB",
              builtin: true, releaseOnly: true),
    ElfSource(id: "builtin-aniketoshen", name: "AniketosHEN_2.0",
              url: "https://github.com/Andrew-dll/AniketosHEN_2.0", fw: "HEN",
              builtin: true, releaseOnly: true),
    ElfSource(id: "builtin-elfldr", name: "elfldr",
              url: "https://github.com/ps5-payload-dev/elfldr", fw: "loader",
              builtin: true, releaseOnly: true),
    ElfSource(id: "builtin-shsrv", name: "shsrv",
              url: "https://github.com/ps5-payload-dev/shsrv", fw: "shell",
              builtin: true, releaseOnly: true),
    ElfSource(id: "builtin-ftpsrv", name: "ftpsrv",
              url: "https://github.com/ps5-payload-dev/ftpsrv", fw: "ftp",
              builtin: true, releaseOnly: true),
    ElfSource(id: "builtin-shadowmount", name: "ShadowMountPlus",
              url: "https://github.com/drakmor/ShadowMountPlus", fw: "14.00–14.42",
              builtin: true, releaseOnly: true),
    // Сборка Kraken с retail-fallback: на джейлнутой retail-консоли 14.x ядровые проверки
    // врут (sceKernelIsGenuineCEX→0, IsGenuineTestKit→1), и upstream-ELF не находит оффсеты
    // («no offsets for kit=TestKit») и не ставит хуки ShellCore. Этот билд при неверной
    // детекции кита подставляет retail-профиль. Закреплён на коммите (sha256 c86272…).
    ElfSource(id: "builtin-shadowmount-kraken", name: "ShadowMountPlus-Kraken",
              url: "https://github.com/MotoSquid/PS5-Kraken-Jailbreak", fw: "14.00–14.10 retail",
              builtin: true, releaseOnly: true,
              directURL: "https://raw.githubusercontent.com/MotoSquid/PS5-Kraken-Jailbreak/b72bdbc5946b1a77e686896c58e59c2ca05a91e8/artifacts/shadowmountplus/shadowmountplus.elf",
              directTag: "retail-fallback"),
]

// Метод установки джейла: elf — Mac раздаёт host.py и шлёт ELF на :9021; dnsRemote — консоль ставит DNS и открывает страницу в браузере.
enum JBMethod { case elf, dnsRemote }

// Профиль джейлбрейка в реестре. Реестр встроенный, пополняется нами по мере выхода новых джейлов.
struct Jailbreak: Identifiable, Hashable {
    let id: String
    let name: String
    let author: String
    let fw: String          // отображаемые прошивки
    let method: JBMethod
    let dns: String         // для dnsRemote
    let url: String         // для dnsRemote
    let note: String        // ключ локализации с примечанием/предупреждением
    let repo: String        // owner/repo — источник версий и ELF для .elf-джейлов ("" если версий нет)
    let source: String      // ссылка на git/страницу разработчиков джейла
}

let BUILTIN_JAILBREAKS: [Jailbreak] = [
    Jailbreak(id: "kraken", name: "Kraken", author: "MotoSquid / scene",
              fw: "14.00 / 14.10", method: .elf, dns: "", url: "", note: "jb.kraken.note",
              repo: "MotoSquid/PS5-Kraken-Jailbreak",
              source: "https://github.com/MotoSquid/PS5-Kraken-Jailbreak"),
    Jailbreak(id: "elnino", name: "ElNino", author: "BreadJS + Ascend",
              fw: "14.00 / 14.10 / 14.22 / 14.23", method: .dnsRemote,
              dns: "151.80.59.238", url: "https://breadjs.github.io/elnino", note: "jb.elnino.note",
              repo: "",
              source: "https://github.com/BreadJS/elnino"),
]

final class AppModel: ObservableObject {
    private let d = UserDefaults.standard

    @Published var pcIP = ""
    @Published var ps5IP = "" { didSet { d.set(ps5IP, forKey: "ps5IP") } }
    @Published var port = "9021" { didSet { d.set(port, forKey: "port") } }
    @Published var autoJailbreak = true
    @Published var autoHEN = true
    @Published var delay = "3.0"
    // Единственная видимая пользователю папка — корень для файлов программы.
    @Published var baseDir = (NSHomeDirectory() as NSString).appendingPathComponent("Documents/ps5-dev")
    // Рабочая папка текущего джейла внутри baseDir — программа сама выбирает её по репозиторию джейла.
    // Пользователь её не настраивает и не видит. Для джейлов без репозитория (ElNino) совпадает с baseDir.
    var hostDir: String {
        let repoName = (jailbreak.repo as NSString).lastPathComponent
        return repoName.isEmpty ? baseDir : baseDir + "/" + repoName
    }
    @Published var log = ""
    @Published var busy = false

    // статус
    @Published var ps5Online: Bool? = nil
    @Published var port9021 = false
    @Published var hostRunning = false
    @Published var autoMonitor = false
    @Published var checking = false
    @Published var tab = 0
    @Published var lang: Lang = .ru { didSet { d.set(lang.rawValue, forKey: "lang") } }
    func tr(_ k: String) -> String { loc(k, lang) }

    // перетаскиваемые разделители
    @Published var logHeight: CGFloat = 150
    @Published var sidebarWidth: CGFloat = 150
    private var logStart: CGFloat?
    private var sideStart: CGFloat?
    func dragLog(_ t: CGFloat, ended: Bool) {
        if logStart == nil { logStart = logHeight }
        logHeight = min(460, max(90, (logStart ?? logHeight) - t))
        if ended { logStart = nil; d.set(Double(logHeight), forKey: "logHeight") }
    }
    func dragSidebar(_ t: CGFloat, ended: Bool) {
        if sideStart == nil { sideStart = sidebarWidth }
        sidebarWidth = min(300, max(120, (sideStart ?? sidebarWidth) + t))
        if ended { sideStart = nil; d.set(Double(sidebarWidth), forKey: "sidebarWidth") }
    }

    @Published var ipCopied = false
    func copyPCIP() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pcIP.t, forType: .string)
        ipCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { self.ipCopied = false }
    }

    // активный джейл из реестра
    @Published var jailbreakID = "kraken" { didSet {
        d.set(jailbreakID, forKey: "jailbreakID")
        selectedVersion = d.string(forKey: "ver.\(jailbreakID)") ?? ""
        refreshVersions()
    } }
    var jailbreak: Jailbreak { BUILTIN_JAILBREAKS.first { $0.id == jailbreakID } ?? BUILTIN_JAILBREAKS[0] }
    @Published var jailPicked = false   // пока false — показываем только карточки выбора джейла

    // версии текущего джейла: список доступных (новые сверху) + выбранная (своя для каждого джейла)
    @Published var jbVersions: [String] = []
    @Published var selectedVersion = ""
    @Published var versionsBusy = false
    // если выбранная версия устарела — какую свежую предложить
    var newerVersion: String? {
        guard !selectedVersion.isEmpty, let latest = jbVersions.first, latest != selectedVersion else { return nil }
        return latest
    }

    // Проверка доступных версий джейла (только список, без скачивания). Зовётся при старте и смене джейла.
    func refreshVersions() {
        let jb = jailbreak
        guard jb.method == .elf, !jb.repo.isEmpty else {
            DispatchQueue.main.async { self.jbVersions = []; self.versionsBusy = false }; return
        }
        guard let url = URL(string: "https://api.github.com/repos/\(jb.repo)/tags") else { return }
        DispatchQueue.main.async { self.versionsBusy = true }
        var req = URLRequest(url: url)
        req.setValue("KrakenHelper", forHTTPHeaderField: "User-Agent")   // без личных данных
        req.timeoutInterval = 12
        URLSession.shared.dataTask(with: req) { data, _, _ in
            var names: [String] = []
            if let data = data, let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                names = arr.compactMap { $0["name"] as? String }
            }
            DispatchQueue.main.async { self.versionsBusy = false; self.jbVersions = names }
        }.resume()
    }

    // Скачивает выбранную версию в рабочий репозиторий (fetch + checkout тега) и обновляет список ELF.
    func loadVersion(_ tag: String) {
        guard !tag.isEmpty, tag != selectedVersion else { return }
        let jb = jailbreak
        guard jb.method == .elf, !jb.repo.isEmpty else { return }
        busy = true
        line(tr("ver.loading").replacingOccurrences(of: "{v}", with: tag))
        DispatchQueue.global().async {
            let git = "/usr/bin/git"
            let dir = self.hostDir
            guard FileManager.default.fileExists(atPath: dir + "/.git") else {
                DispatchQueue.main.async { self.busy = false; self.line(self.tr("ver.norepo")) }; return
            }
            _ = runCmd(git, ["-C", dir, "fetch", "--tags", "--force", "origin"])
            let r = runCmd(git, ["-C", dir, "checkout", "-f", tag])
            DispatchQueue.main.async {
                self.busy = false
                if r.code == 0 {
                    self.selectedVersion = tag
                    self.d.set(tag, forKey: "ver.\(self.jailbreakID)")
                    self.line(self.tr("ver.loaded").replacingOccurrences(of: "{v}", with: tag))
                    self.refreshElf()
                } else {
                    self.line(self.tr("ver.failed").replacingOccurrences(of: "{v}", with: tag))
                }
            }
        }
    }

    @Published var copiedKey = ""   // какой элемент только что скопирован (для галочки)
    func copyValue(_ s: String, key: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        copiedKey = key
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { if self.copiedKey == key { self.copiedKey = "" } }
    }
    func openURLString(_ s: String) { if let u = URL(string: s) { NSWorkspace.shared.open(u) } }

    // версии
    @Published var currentVersion = "—"
    @Published var latestVersion = "—"
    @Published var backups: [BackupItem] = []
    @Published var selectedBackup: String = ""

    // Payload-ы: по одной группе на файл (папка джейла + источники + свои), версии — из истории git.
    @Published var elfGroups: [PayloadGroup] = []
    @Published var selectedGroups: [String] = []              // id групп в порядке отправки
    @Published var chosenVersion: [String: String] = [:]      // groupId → выбранный sha ("" = текущая)
    @Published var expandedGroups: Set<String> = []           // раскрытые списки версий
    @Published var collapsedSources: Set<String> = []         // свёрнутые секции-источники (по origin)
    @Published var groupVersions: [String: [PayloadVersion]] = [:]  // кэш истории по groupId
    @Published var loadingVersions: Set<String> = []          // группы, по которым читаем историю
    private var customElfPaths: [String] = []

    // источники ELF (пользовательские git-репозитории)
    @Published var sources: [ElfSource] = []
    @Published var newSourceURL = ""
    @Published var newSourceFW = ""

    // первый запуск / обновления
    private var startupDone = false

    // самообновление приложения (отдельно от обновления репозиториев)
    @Published var appRepo = "goryachy/ps5-trident" { didSet { d.set(appRepo, forKey: "appRepo") } }   // owner/repo на GitHub (автообновление)
    @Published var appUpdateAvailable = false   // доступна новая версия приложения → бейдж «Обновить!»
    @Published var appLatest = ""               // тег новой версии
    @Published var appChangelog = ""            // что поменялось (из коммитов)
    @Published var appDownloadURL = ""          // ссылка на скачивание
    var appVersion: String { (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0" }

    private var proc: Process?
    private var timer: Timer?

    init() {
        if let s = d.string(forKey: "ps5IP") { ps5IP = s }
        if let s = d.string(forKey: "port"), !s.isEmpty { port = s }
        if let c = d.stringArray(forKey: "customElf") { customElfPaths = c }
        if let data = d.data(forKey: "elfSources"), let arr = try? JSONDecoder().decode([ElfSource].self, from: data) { sources = arr }
        seedBuiltinSources()
        if let s = d.string(forKey: "appRepo") { appRepo = s }
        if let s = d.string(forKey: "jailbreakID") { jailbreakID = s }
        selectedVersion = d.string(forKey: "ver.\(jailbreakID)") ?? ""
        if let lg = d.string(forKey: "lang"), let v = Lang(rawValue: lg) { lang = v }
        if d.object(forKey: "logHeight") != nil { logHeight = min(460, max(90, CGFloat(d.double(forKey: "logHeight")))) }
        if d.object(forKey: "sidebarWidth") != nil { sidebarWidth = min(300, max(120, CGFloat(d.double(forKey: "sidebarWidth")))) }
        refreshPCIP()
        refreshBackups()
        refreshCurrentVersion()
        refreshElf()
    }

    var portNum: UInt16 { UInt16(port.t) ?? 9021 }

    private static let logTime: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .none; f.timeStyle = .medium; return f
    }()
    private func appendLog(_ s: String) {
        log += s
        if log.count > 24_000 { log = "…\n" + log.suffix(18_000) }   // не даём логу расти бесконечно
    }
    func line(_ s: String) {
        let ts = AppModel.logTime.string(from: Date())
        DispatchQueue.main.async { self.appendLog("[\(ts)] \(s)\n") }
    }
    func raw(_ s: String) { DispatchQueue.main.async { self.appendLog(s) } }

    func refreshPCIP() {
        if let ip = Net.localIPv4() { pcIP = ip } else { pcIP = "не определён" }
    }

    // MARK: статус сети / консоли

    func refreshStatus() {
        if checking { return }          // не накладываем проверки (таймер + ручное нажатие)
        checking = true
        let ps5 = ps5IP.t
        DispatchQueue.global().async {
            let hostRun = runCmd("/usr/bin/pgrep", ["-f", "python.*host\\.py"]).code == 0
            var p9021 = false
            var online: Bool? = nil
            if !ps5.isEmpty {
                p9021 = Net.probe(ps5, 9021, timeout: 0.6)
                if p9021 { online = true }
                else {
                    let ping = runCmd("/sbin/ping", ["-c1", "-W1000", "-t2", ps5]).code == 0
                    online = ping || Net.probe(ps5, 9048, timeout: 0.4) || Net.probe(ps5, 5055, timeout: 0.4)
                }
            }
            DispatchQueue.main.async {
                self.hostRunning = hostRun
                self.port9021 = p9021
                self.ps5Online = ps5.isEmpty ? nil : online
                self.checking = false
            }
        }
    }

    func setMonitor(_ on: Bool) {
        timer?.invalidate(); timer = nil
        if on {
            timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.refreshStatus() }
            refreshStatus()
        }
    }

    // Отключение от текущей консоли — чтобы подключиться к другой (у кого несколько PS5).
    // Останавливаем автопроверку, чистим адрес и сбрасываем статус; host.py не трогаем.
    func disconnect() {
        if autoMonitor { autoMonitor = false; setMonitor(false) }
        ps5IP = ""
        ps5Online = nil
        port9021 = false
        checking = false
    }

    // MARK: версии

    func refreshCurrentVersion() {
        DispatchQueue.global().async {
            let git = "/usr/bin/git"
            let dir = self.hostDir
            guard FileManager.default.fileExists(atPath: dir + "/.git") else {
                DispatchQueue.main.async { self.currentVersion = "репозиторий не найден" }; return
            }
            let ver = runCmd(git, ["-C", dir, "describe", "--tags", "--always"]).out.t
            let br  = runCmd(git, ["-C", dir, "rev-parse", "--abbrev-ref", "HEAD"]).out.t
            let dt  = runCmd(git, ["-C", dir, "log", "-1", "--format=%cd", "--date=short"]).out.t
            DispatchQueue.main.async { self.currentVersion = "\(ver) · \(br) · \(dt)" }
        }
    }

    func checkLatest() {
        line(tr("log.checkver"))
        guard let url = URL(string: "https://api.github.com/repos/MotoSquid/PS5-Kraken-Jailbreak/tags") else { return }
        var req = URLRequest(url: url)
        req.setValue("KrakenHelper", forHTTPHeaderField: "User-Agent")   // без личных данных
        req.timeoutInterval = 12
        URLSession.shared.dataTask(with: req) { data, _, err in
            if let err = err { self.line(self.tr("log.net").replacingOccurrences(of: "{e}", with: err.localizedDescription)); return }
            if let data = data,
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
               let name = arr.first?["name"] as? String {
                DispatchQueue.main.async { self.latestVersion = name }
                self.line(self.tr("log.latestver").replacingOccurrences(of: "{v}", with: name))
            } else {
                self.line(self.tr("log.noverlist"))
            }
        }.resume()
    }

    func refreshBackups() {
        let dir = baseDir + "/backups"
        var items: [BackupItem] = []
        if let dates = try? FileManager.default.contentsOfDirectory(atPath: dir).sorted(by: >) {
            for date in dates {
                let dp = dir + "/" + date
                if let subs = try? FileManager.default.contentsOfDirectory(atPath: dp) {
                    for s in subs where s.hasPrefix("PS5-Kraken-Jailbreak__") {
                        let short = s.replacingOccurrences(of: "PS5-Kraken-Jailbreak__", with: "")
                        items.append(BackupItem(id: dp + "/" + s, label: "\(date) · \(short)", path: dp + "/" + s))
                    }
                }
            }
        }
        DispatchQueue.main.async {
            self.backups = items
            if self.selectedBackup.isEmpty { self.selectedBackup = items.first?.id ?? "" }
        }
    }

    // Удаление одного бэкапа (необратимо → подтверждение).
    func deleteBackup(_ id: String) {
        guard !id.isEmpty, FileManager.default.fileExists(atPath: id) else { return }
        let label = backups.first(where: { $0.id == id })?.label ?? id
        let a = NSAlert()
        a.messageText = tr("bk.del.title")
        a.informativeText = tr("bk.del.msg").replacingOccurrences(of: "{name}", with: label)
        a.addButton(withTitle: tr("bk.del.ok")).hasDestructiveAction = true
        a.addButton(withTitle: tr("setup.cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        try? FileManager.default.removeItem(atPath: id)
        let parent = (id as NSString).deletingLastPathComponent   // папка даты
        if let rest = try? FileManager.default.contentsOfDirectory(atPath: parent), rest.isEmpty {
            try? FileManager.default.removeItem(atPath: parent)
        }
        if selectedBackup == id { selectedBackup = "" }
        line(tr("bk.del.done"))
        refreshBackups(); refreshElf()
    }

    // Удаление всех бэкапов сразу (необратимо → подтверждение).
    func deleteAllBackups() {
        let dir = baseDir + "/backups"
        guard !backups.isEmpty, FileManager.default.fileExists(atPath: dir) else { return }
        let a = NSAlert()
        a.messageText = tr("bk.delall.title")
        a.informativeText = tr("bk.delall.msg").replacingOccurrences(of: "{n}", with: "\(backups.count)")
        a.addButton(withTitle: tr("bk.delall.ok")).hasDestructiveAction = true
        a.addButton(withTitle: tr("setup.cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        try? FileManager.default.removeItem(atPath: dir)
        selectedBackup = ""
        line(tr("bk.del.done"))
        refreshBackups(); refreshElf()
    }

    func openInFinder(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    // MARK: ELF-варианты (папка artifacts/kstuff + свои)

    var elfDir: String { hostDir + "/artifacts/kstuff" }

    // Что показывать в загрузчике.
    // Порт 9021 (elfldr) принимает только исполняемые ELF: файлы .elf и «сырые» .bin
    // (тот же ELF-пейлоад без расширения). Остальное слать нельзя — поэтому не показываем.
    private static let payloadExt: Set<String> = ["elf", "bin"]
    private func isPayload(_ relOrName: String) -> Bool {
        let base = (relOrName as NSString).lastPathComponent.lowercased()
        if base.hasPrefix(".") { return false }                       // .gitignore, .DS_Store и пр.
        return AppModel.payloadExt.contains((base as NSString).pathExtension)
    }

    private func fwLabel(_ f: String) -> String {
        let l = f.lowercased()
        if l.contains("14.00") { return "FW 14.00" }
        if l.contains("14.10") { return "FW 14.10" }
        if l.contains("hen")   { return "HEN" }
        if l.hasSuffix(".bin") { return "payload" }
        return "ELF"
    }
    private func fileSize(_ path: String) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int) ?? 0
    }

    // Метка прошивки для payload из источника: сначала из имени файла, иначе — метка репозитория.
    private func fwLabelSrc(_ f: String, _ srcFW: String) -> String {
        let l = f.lowercased()
        if l.contains("14.00") { return "FW 14.00" }
        if l.contains("14.10") { return "FW 14.10" }
        if l.contains("hen")   { return "HEN" }
        let t = srcFW.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return l.hasSuffix(".bin") ? "payload" : "ELF" }
        return t.lowercased().hasPrefix("fw") ? t : "FW \(t)"
    }

    // Собирает группы payload-ов: папка текущего джейла + все источники + свои файлы.
    // Одна группа = один файл; версии к ней подтягиваются лениво из истории git при раскрытии.
    func refreshElf() {
        let seen = Set(d.stringArray(forKey: "elfSeen") ?? [])
        var groups: [PayloadGroup] = []
        var names: [String] = []

        // 1) Папка текущего джейла (клон репо): artifacts/kstuff/*
        let jailRoot = hostDir
        let jailIsGit = FileManager.default.fileExists(atPath: jailRoot + "/.git")
        let kdir = elfDir
        if let files = try? FileManager.default.contentsOfDirectory(atPath: kdir) {
            for f in files.sorted() where isPayload(f) {
                let path = kdir + "/" + f
                let rel = "artifacts/kstuff/" + f
                names.append(f)
                groups.append(PayloadGroup(id: "jail::" + rel, file: f, fw: fwLabel(f),
                                           origin: jailbreak.name, custom: false,
                                           gitRoot: jailIsGit ? jailRoot : "", relPath: jailIsGit ? rel : "",
                                           headPath: path, headSize: fileSize(path), isNew: !seen.contains(f)))
            }
        }

        // 2) Пользовательские источники (любая вложенность, любой формат-payload)
        for s in sources {
            let root = baseDir + "/sources/" + s.name
            let isGit = FileManager.default.fileExists(atPath: root + "/.git")
            var srcGroups: [PayloadGroup] = []
            if let en = FileManager.default.enumerator(atPath: root) {
                for case let rel as String in en {
                    if rel == ".git" || rel.hasPrefix(".git/") || rel.contains("/.git/") { continue }
                    guard isPayload(rel) else { continue }
                    let path = root + "/" + rel
                    let name = (rel as NSString).lastPathComponent
                    srcGroups.append(PayloadGroup(id: "src:" + s.name + "::" + rel, file: name,
                                                  fw: fwLabelSrc(name, s.fw), origin: s.name, custom: false,
                                                  gitRoot: isGit ? root : "", relPath: isGit ? rel : "",
                                                  headPath: path, headSize: fileSize(path), isNew: false))
                }
            }
            groups.append(contentsOf: srcGroups.sorted { $0.file < $1.file })

            // 2b) Релизы GitHub как версии: одна группа на имя payload-ассета, «последняя» версия = свежайший релиз с ним
            if let repo = repoFromURL(s.url) {
                let rels = readReleases(s.name)
                var seenAsset = Set<String>()
                for rel in rels {
                    guard let tag = rel["tag"] as? String, let assets = rel["assets"] as? [[String: String]] else { continue }
                    for a in assets {
                        guard let name = a["name"], !seenAsset.contains(name) else { continue }
                        seenAsset.insert(name)
                        let local = relCacheDir(s.name) + "/" + tag + "-" + name
                        let hp = FileManager.default.fileExists(atPath: local) ? local : ""
                        groups.append(PayloadGroup(id: "rel:" + s.name + "::" + name, file: name,
                                                   fw: fwLabelSrc(name, s.fw), origin: s.name, custom: false,
                                                   gitRoot: "", relPath: "",
                                                   headPath: hp, headSize: hp.isEmpty ? 0 : fileSize(hp),
                                                   isNew: false, releaseRepo: repo))
                    }
                }
            }
        }

        // 3) Свои файлы (без истории — можно убрать из списка)
        let liveCustom = customElfPaths.filter { FileManager.default.fileExists(atPath: $0) }
        let customChanged = liveCustom != customElfPaths
        for p in liveCustom {
            let f = (p as NSString).lastPathComponent
            groups.append(PayloadGroup(id: "custom::" + p, file: f, fw: fwLabel(f),
                                       origin: tr("origin.custom"), custom: true,
                                       gitRoot: "", relPath: "", headPath: p, headSize: fileSize(p), isNew: false))
        }

        DispatchQueue.main.async {
            if customChanged { self.customElfPaths = liveCustom; self.d.set(liveCustom, forKey: "customElf") }
            self.elfGroups = groups
            let ids = Set(groups.map { $0.id })
            self.selectedGroups = self.selectedGroups.filter { ids.contains($0) }
            self.chosenVersion = self.chosenVersion.filter { ids.contains($0.key) }
            self.expandedGroups = self.expandedGroups.filter { ids.contains($0) }
            self.groupVersions = self.groupVersions.filter { ids.contains($0.key) }
            self.d.set(Array(seen.union(names)), forKey: "elfSeen")
        }
    }

    // MARK: версии payload-а (история git)

    func toggleExpand(_ g: PayloadGroup) {
        if expandedGroups.contains(g.id) { expandedGroups.remove(g.id) }
        else { expandedGroups.insert(g.id); loadVersions(g) }
    }

    func toggleSource(_ origin: String) {
        if collapsedSources.contains(origin) { collapsedSources.remove(origin) }
        else { collapsedSources.insert(origin) }
    }

    // Источники в порядке первого появления: папка джейла → репозитории → свои файлы.
    var sourceOrder: [String] {
        var seen = Set<String>(); var out: [String] = []
        for g in elfGroups where !seen.contains(g.origin) { seen.insert(g.origin); out.append(g.origin) }
        return out
    }
    func groupsOf(_ origin: String) -> [PayloadGroup] { elfGroups.filter { $0.origin == origin } }
    func selectedCountIn(_ origin: String) -> Int {
        elfGroups.filter { $0.origin == origin && selectedGroups.contains($0.id) }.count
    }

    // Лениво читает git log по пути файла. Первая строка = текущая версия (sha=""), остальные — прошлые.
    func loadVersions(_ g: PayloadGroup) {
        if groupVersions[g.id] != nil { return }
        if !g.releaseRepo.isEmpty {
            let rels = readReleases(g.origin)
            var vers: [PayloadVersion] = []
            var first = true
            for rel in rels {
                guard let tag = rel["tag"] as? String,
                      let assets = rel["assets"] as? [[String: String]],
                      assets.contains(where: { $0["name"] == g.file }) else { continue }
                let date = (rel["date"] as? String) ?? ""
                let subj = (rel["name"] as? String) ?? tag
                vers.append(PayloadVersion(id: g.id + "@" + (first ? "" : tag),
                                           sha: first ? "" : tag, date: date, subject: subj, isHead: first))
                first = false
            }
            if vers.isEmpty { vers = [PayloadVersion(id: g.id + "@", sha: "", date: "", subject: "", isHead: true)] }
            groupVersions[g.id] = vers
            return
        }
        guard !g.gitRoot.isEmpty, !g.relPath.isEmpty else {
            groupVersions[g.id] = [PayloadVersion(id: g.id + "@", sha: "", date: "", subject: "", isHead: true)]
            return
        }
        loadingVersions.insert(g.id)
        let root = g.gitRoot, rel = g.relPath, gid = g.id
        DispatchQueue.global().async {
            let r = runCmd("/usr/bin/git", ["-C", root, "log", "--follow",
                                            "--date=short", "--format=%H%x1f%ad%x1f%s", "--", rel])
            var vers: [PayloadVersion] = []
            for (i, ln) in r.out.split(separator: "\n", omittingEmptySubsequences: true).enumerated() {
                let parts = ln.components(separatedBy: "\u{1f}")
                guard parts.count >= 3 else { continue }
                let head = (i == 0)
                vers.append(PayloadVersion(id: gid + "@" + (head ? "" : parts[0]),
                                           sha: head ? "" : parts[0], date: parts[1],
                                           subject: parts[2], isHead: head))
            }
            if vers.isEmpty { vers = [PayloadVersion(id: gid + "@", sha: "", date: "", subject: "", isHead: true)] }
            DispatchQueue.main.async { self.groupVersions[gid] = vers; self.loadingVersions.remove(gid) }
        }
    }

    // MARK: выбор payload-ов и версий

    func toggleGroup(_ id: String) {
        if let i = selectedGroups.firstIndex(of: id) { selectedGroups.remove(at: i) }
        else { selectedGroups.append(id) }
    }
    func groupOrder(_ id: String) -> Int? {
        guard let i = selectedGroups.firstIndex(of: id) else { return nil }
        return i + 1
    }
    func chosenSha(_ gid: String) -> String { chosenVersion[gid] ?? "" }
    func chooseVersion(_ gid: String, _ sha: String) { chosenVersion[gid] = sha }
    func chosenLabel(_ g: PayloadGroup) -> String {
        let sha = chosenSha(g.id)
        if sha.isEmpty { return tr("ver.latest") }
        let short = String(sha.prefix(7))
        if let v = groupVersions[g.id]?.first(where: { $0.sha == sha }), !v.date.isEmpty {
            return v.date + " · " + short
        }
        return short
    }

    func addCustomElf(_ url: URL) {
        let p = url.path
        if !customElfPaths.contains(p) { customElfPaths.append(p); d.set(customElfPaths, forKey: "customElf") }
        refreshElf()
    }
    func removeCustomGroup(_ g: PayloadGroup) {
        customElfPaths.removeAll { $0 == g.headPath }
        d.set(customElfPaths, forKey: "customElf")
        refreshElf()
    }

    // Путь к файлу нужной версии: текущий файл на диске или извлечённый из git в кэш.
    private func resolvePayload(_ g: PayloadGroup, sha: String) -> URL? {
        if !g.releaseRepo.isEmpty {
            let rels = readReleases(g.origin)
            var tag = sha
            if tag.isEmpty {
                tag = (rels.first(where: { ($0["assets"] as? [[String: String]])?.contains { $0["name"] == g.file } == true })?["tag"] as? String) ?? ""
            }
            if tag.isEmpty { return FileManager.default.fileExists(atPath: g.headPath) ? URL(fileURLWithPath: g.headPath) : nil }
            guard let rel = rels.first(where: { ($0["tag"] as? String) == tag }),
                  let assets = rel["assets"] as? [[String: String]],
                  let a = assets.first(where: { $0["name"] == g.file }), let url = a["url"] else { return nil }
            let dir = relCacheDir(g.origin)
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let dest = dir + "/" + tag + "-" + g.file
            if FileManager.default.fileExists(atPath: dest), fileSize(dest) > 0 { return URL(fileURLWithPath: dest) }
            let r = runCmd("/usr/bin/curl", ["-sL", "-H", "User-Agent: KrakenHelper", "-o", dest, url])
            return (r.code == 0 && fileSize(dest) > 0) ? URL(fileURLWithPath: dest) : nil
        }
        if sha.isEmpty {
            return FileManager.default.fileExists(atPath: g.headPath) ? URL(fileURLWithPath: g.headPath) : nil
        }
        guard !g.gitRoot.isEmpty, !g.relPath.isEmpty else { return nil }
        let cacheDir = baseDir + "/.versions-cache"
        try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        let out = cacheDir + "/" + String(sha.prefix(10)) + "-" + g.file
        if FileManager.default.fileExists(atPath: out), fileSize(out) > 0 { return URL(fileURLWithPath: out) }
        let tmp = cacheDir + "/.tmp-" + UUID().uuidString + "-" + g.file
        let r = runCmd("/bin/sh", ["-c", "git -C " + shq(g.gitRoot) + " show "
                                   + shq(sha + ":" + g.relPath) + " > " + shq(tmp)])
        guard r.code == 0, fileSize(tmp) > 0 else { return nil }
        try? FileManager.default.moveItem(atPath: tmp, toPath: out)
        return FileManager.default.fileExists(atPath: out) ? URL(fileURLWithPath: out) : URL(fileURLWithPath: tmp)
    }

    func sendSelected() {
        let ps5 = ps5IP.t; guard !ps5.isEmpty else { line(tr("log.needip")); return }
        let picks: [(PayloadGroup, String)] = selectedGroups.compactMap { id in
            guard let g = elfGroups.first(where: { $0.id == id }) else { return nil }
            return (g, chosenSha(id))
        }
        guard !picks.isEmpty else { line(tr("log.needpick")); return }
        let dl = Double(delay) ?? 3.0
        busy = true
        line(tr("log.sendingn").replacingOccurrences(of: "{n}", with: "\(picks.count)").replacingOccurrences(of: "{d}", with: "\(dl)"))
        DispatchQueue.global().async {
            for (i, pk) in picks.enumerated() {
                let (g, sha) = pk
                let tag = sha.isEmpty ? "" : " @" + String(sha.prefix(7))
                guard let url = self.resolvePayload(g, sha: sha) else {
                    self.line("[\(i+1)/\(picks.count)] ✗ " + self.tr("log.fetchfail").replacingOccurrences(of: "{f}", with: g.file + tag))
                    continue
                }
                self.line("[\(i+1)/\(picks.count)] \(g.file)\(tag)")
                self.sendOne(ps5: ps5, url: url)
                if i < picks.count - 1 {
                    self.line("  " + self.tr("log.waitport"))
                    var w = 0.0
                    while w < max(dl, 1.0) + 10 { if Net.probe(ps5, self.portNum, timeout: 0.4) { break }; Thread.sleep(forTimeInterval: 0.5); w += 0.5 }
                    Thread.sleep(forTimeInterval: dl)
                }
            }
            self.line(self.tr("log.done"))
            DispatchQueue.main.async { self.busy = false }
        }
    }

    // MARK: host.py

    private func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    func startHost() {
        let pc = pcIP.t, ps5 = ps5IP.t, dir = hostDir
        guard FileManager.default.fileExists(atPath: dir + "/host.py") else { line(tr("log.nohostpy").replacingOccurrences(of: "{d}", with: dir)); return }
        if ps5.isEmpty && (autoJailbreak || autoHEN) {
            line(tr("log.autoneedip"))
            return
        }
        var cmd = "cd \(shq(dir)) && sudo python3 host.py"
        if pc.contains(".") { cmd += " --ip \(shq(pc))" }   // иначе host.py определит IP сам (не шлём «не определён»)
        if !ps5.isEmpty { cmd += " --ps5 \(shq(ps5))" }
        if autoJailbreak { cmd += " --auto-jailbreak" }
        if autoHEN { cmd += " --auto-hen-on-success" }
        line(tr("log.starthost"))
        // Пишем .command-скрипт и открываем через `open` — это НЕ требует разрешения
        // на отправку Apple-событий в Terminal (иначе macOS возвращает ошибку -1743).
        let body = "#!/bin/bash\nclear\necho '— PS5 Trident: host.py —'\n\(cmd)\necho\necho '[host.py завершён — окно можно закрыть]'\n"
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("krakenhelper-host.command")
        do {
            try body.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        } catch { line(tr("log.prepfail").replacingOccurrences(of: "{e}", with: error.localizedDescription)); return }
        let r = runCmd("/usr/bin/open", ["-a", "Terminal", path])
        if r.code != 0 { line(tr("log.termfail").replacingOccurrences(of: "{e}", with: r.out.t)) }
        // host.py поднимается не мгновенно — перепроверим статус, чтобы шаги обновились сами
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.refreshStatus() }
    }

    func stopHost() {
        line(tr("log.stophost"))
        let script = "do shell script \"/usr/bin/pkill -f 'python.*host[.]py' ; true\" with administrator privileges"
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
        if let err = err { line(tr("log.stopfail").replacingOccurrences(of: "{e}", with: "\(err)")) } else { line(tr("log.stopped")) }
        // оптимистично гасим индикаторы и перепроверяем
        hostRunning = false; port9021 = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.refreshStatus() }
    }

    // MARK: обновление репо

    func updateRepos() {
        let script = baseDir + "/update_repos.sh"
        writeUpdateScript()   // всегда пишем свежую версию скрипта (возврат на ветку и т.п.)
        guard FileManager.default.fileExists(atPath: script) else { line(tr("log.noupdscript").replacingOccurrences(of: "{d}", with: baseDir)); return }
        line(tr("log.updrepos"))
        busy = true
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script, baseDir]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        let h = pipe.fileHandleForReading
        h.readabilityHandler = { fh in let dd = fh.availableData; if !dd.isEmpty, let s = String(data: dd, encoding: .utf8) { self.raw(s) } }
        p.terminationHandler = { _ in
            h.readabilityHandler = nil
            DispatchQueue.main.async {
                self.busy = false; self.proc = nil
                // снова на ветке — сбрасываем «выбранную версию», чтобы не предлагать уже установленное
                self.selectedVersion = ""
                self.d.removeObject(forKey: "ver.\(self.jailbreakID)")
                self.refreshBackups(); self.refreshElf(); self.refreshVersions()
            }
        }
        do { try p.run(); proc = p } catch { line(tr("log.updfail").replacingOccurrences(of: "{e}", with: "\(error)")); busy = false }
    }

    // MARK: первый запуск, окружение и проверка обновлений

    // Вызывается из ContentView.onAppear один раз за сессию.
    func startup() {
        guard !startupDone else { return }
        startupDone = true
        DispatchQueue.global().async {
            let hasCLT = runCmd("/usr/bin/xcode-select", ["-p"]).code == 0
            let hasRepo = FileManager.default.fileExists(atPath: self.hostDir + "/host.py")
            DispatchQueue.main.async {
                if !hasRepo { self.promptFirstRun(hasCLT: hasCLT) }
                else { self.checkUpdatesOnStartup() }
                self.checkAppUpdate()   // независимо от обновления репозиториев
                self.refreshVersions()  // проверка доступных версий джейла при старте
                self.ensureBuiltinFiles()  // докачать файлы предустановленных источников (один раз)
            }
        }
    }

    // Нет git/python3 → предложить установку Command Line Tools; иначе предложить скачать репозиторий.
    private func promptFirstRun(hasCLT: Bool) {
        if !hasCLT {
            let a = NSAlert()
            a.messageText = tr("setup.clt.title")
            a.informativeText = tr("setup.clt.msg")
            a.addButton(withTitle: tr("setup.clt.install"))
            a.addButton(withTitle: tr("setup.cancel"))
            if a.runModal() == .alertFirstButtonReturn {
                _ = runCmd("/usr/bin/xcode-select", ["--install"])
                line(tr("setup.clt.after"))
            }
            return
        }
        let a = NSAlert()
        a.messageText = tr("setup.title")
        a.informativeText = tr("setup.need")
        a.addButton(withTitle: tr("setup.download"))
        a.addButton(withTitle: tr("setup.cancel"))
        if a.runModal() == .alertFirstButtonReturn { runSetup() }
    }

    // Загрузка репозитория текущего джейла в его рабочую папку (hostDir = baseDir/<repo>).
    // Идемпотентно: если папка уже склонирована — обновляем (pull), а не клонируем поверх.
    private func runSetup() {
        let jb = jailbreak
        guard !jb.repo.isEmpty else {
            // Джейлы без репозитория (ElNino) ничего не качают — всё делается через DNS/браузер.
            line(tr("setup.norepo"))
            return
        }
        busy = true
        line(tr("setup.working"))
        let base = baseDir
        let dir = hostDir
        let cloneURL = "https://github.com/\(jb.repo).git"
        DispatchQueue.global().async {
            try? FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
            self.writeUpdateScript()
            let fm = FileManager.default
            let isGit = fm.fileExists(atPath: dir + "/.git")
            let occupiedNonGit = !isGit && fm.fileExists(atPath: dir)
                && ((try? fm.contentsOfDirectory(atPath: dir))?.isEmpty == false)
            let r: (code: Int32, out: String)
            if isGit {
                // уже скачано ранее — просто обновляем
                r = runCmd("/usr/bin/git", ["-C", dir, "pull", "--ff-only"])
            } else if occupiedNonGit {
                // папка занята не git-репозиторием — не трогаем её, просим пользователя убрать вручную
                r = (code: 1, out: "")
            } else {
                r = runCmd("/usr/bin/git", ["-C", base, "clone", cloneURL])
            }
            let ok = r.code == 0 || fm.fileExists(atPath: dir + "/.git")
            DispatchQueue.main.async {
                self.busy = false
                if ok {
                    self.line(self.tr("setup.done"))
                    self.refreshElf(); self.refreshBackups(); self.refreshVersions()
                    self.checkUpdatesOnStartup()
                } else if occupiedNonGit {
                    self.line(self.tr("setup.occupied").replacingOccurrences(of: "{dir}", with: dir))
                } else {
                    self.line("git: \(r.out.t)")
                }
            }
        }
    }

    // Проверка новых коммитов на origin/main и предложение скачать.
    private func checkUpdatesOnStartup() {
        let dir = hostDir
        guard FileManager.default.fileExists(atPath: dir + "/.git") else { return }
        DispatchQueue.global().async {
            let git = "/usr/bin/git"
            _ = runCmd(git, ["-C", dir, "fetch", "--quiet", "--tags", "origin"])
            let behind = Int(runCmd(git, ["-C", dir, "rev-list", "--count", "HEAD..origin/main"]).out.t) ?? 0
            let latest = runCmd(git, ["-C", dir, "describe", "--tags", "--abbrev=0", "origin/main"]).out.t
            DispatchQueue.main.async {
                if !latest.isEmpty { self.latestVersion = latest }
                if behind > 0 { self.promptUpdate(count: behind, latest: latest) }
            }
        }
    }

    private func promptUpdate(count: Int, latest: String) {
        let a = NSAlert()
        a.messageText = tr("upd.title")
        a.informativeText = tr("upd.msg")
            .replacingOccurrences(of: "{v}", with: latest.isEmpty ? "—" : latest)
            .replacingOccurrences(of: "{n}", with: "\(count)")
        a.addButton(withTitle: tr("upd.download"))
        a.addButton(withTitle: tr("upd.later"))
        if a.runModal() == .alertFirstButtonReturn { updateRepos() }
    }

    // MARK: самообновление приложения (GitHub Releases + changelog из коммитов)

    // Сравнивает версии вида "v1.2.0"/"1.2": true, если a новее b.
    private func versionGreater(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.trimmingCharacters(in: CharacterSet(charactersIn: "vV ")).split(separator: ".")
                .map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let xi = i < x.count ? x[i] : 0, yi = i < y.count ? y[i] : 0
            if xi != yi { return xi > yi }
        }
        return false
    }

    private func ghRequest(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.setValue("KrakenHelper", forHTTPHeaderField: "User-Agent")   // без личных данных
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.timeoutInterval = 15
        return r
    }

    // Проверка последнего релиза приложения. appRepo пуст → тихо выходим (ни с чем не конфликтует).
    func checkAppUpdate() {
        let repo = appRepo.t
        guard !repo.isEmpty, repo.contains("/"),
              let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { return }
        URLSession.shared.dataTask(with: ghRequest(url)) { data, _, _ in
            guard let data = data,
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = j["tag_name"] as? String else { return }
            guard self.versionGreater(tag, than: self.appVersion) else { return }
            let body = (j["body"] as? String) ?? ""
            let html = (j["html_url"] as? String) ?? ""
            var dl = html
            if let assets = j["assets"] as? [[String: Any]] {
                if let zip = assets.first(where: { (($0["name"] as? String) ?? "").hasSuffix(".zip") }),
                   let u = zip["browser_download_url"] as? String { dl = u }
                else if let u = assets.first?["browser_download_url"] as? String { dl = u }
            }
            self.fetchChangelog(repo: repo, latest: tag, fallback: body) { changelog in
                DispatchQueue.main.async {
                    self.appLatest = tag
                    self.appDownloadURL = dl
                    self.appChangelog = changelog
                    self.appUpdateAvailable = true
                }
            }
        }.resume()
    }

    // Changelog из коммитов: compare от текущего тега к новому; фолбэк — текст релиза.
    private func fetchChangelog(repo: String, latest: String, fallback: String, done: @escaping (String) -> Void) {
        let bases = ["v\(appVersion)", appVersion]   // тег текущей версии может быть с 'v' или без
        func tryBase(_ i: Int) {
            guard i < bases.count,
                  let url = URL(string: "https://api.github.com/repos/\(repo)/compare/\(bases[i])...\(latest)") else {
                done(fallback.t.isEmpty ? "—" : fallback.t); return
            }
            URLSession.shared.dataTask(with: self.ghRequest(url)) { data, resp, _ in
                if let http = resp as? HTTPURLResponse, http.statusCode == 200, let data = data,
                   let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let commits = j["commits"] as? [[String: Any]], !commits.isEmpty {
                    let lines: [String] = commits.compactMap {
                        guard let c = $0["commit"] as? [String: Any], let msg = c["message"] as? String else { return nil }
                        let subject = msg.split(separator: "\n").first.map(String.init) ?? msg
                        return "• " + subject
                    }
                    done(lines.suffix(30).joined(separator: "\n"))
                } else {
                    tryBase(i + 1)
                }
            }.resume()
        }
        tryBase(0)
    }

    // Диалог обновления приложения с перечнем изменений. Приложение не заменяет себя на лету —
    // открываем ссылку на скачивание в браузере и честно подсказываем, что делать дальше.
    func showAppUpdateDialog() {
        let a = NSAlert()
        a.messageText = tr("app.upd.title").replacingOccurrences(of: "{v}", with: appLatest)
        let changes = appChangelog.isEmpty ? "—" : appChangelog
        a.informativeText = tr("app.upd.msg") + "\n\n" + tr("app.upd.changes") + "\n" + changes + "\n\n" + tr("app.upd.after")
        a.addButton(withTitle: tr("app.upd.open"))
        a.addButton(withTitle: tr("upd.later"))
        if a.runModal() == .alertFirstButtonReturn, let u = URL(string: appDownloadURL) {
            NSWorkspace.shared.open(u)
        }
    }

    // Кладём update_repos.sh в baseDir, чтобы опубликованное приложение умело обновляться без внешних файлов.
    private func writeUpdateScript() {
        let path = baseDir + "/update_repos.sh"
        let script = #"""
#!/bin/bash
# Бекап текущих версий репозиториев в backups/<дата>/, затем git pull.
# Использование: update_repos.sh [BASE_DIR]   (по умолчанию — папка скрипта)
set -u
BASE="${1:-$(cd "$(dirname "$0")" && pwd)}"
cd "$BASE" || { echo "нет папки $BASE"; exit 1; }

REPOS="mja00-kstuff-ng EchoStretch-kstuff-ng PS5-Kraken-Jailbreak"
TS="$(date +%Y-%m-%d_%H%M%S)"
BK="$BASE/backups/$TS"

echo "=== 1) Бекап текущих версий -> backups/$TS ==="
for d in $REPOS; do
  if [ ! -d "$BASE/$d/.git" ]; then echo "  пропуск $d (нет .git)"; continue; fi
  sha="$(git -C "$BASE/$d" rev-parse --short HEAD 2>/dev/null)"
  br="$(git -C "$BASE/$d" rev-parse --abbrev-ref HEAD 2>/dev/null | tr '/' '-')"
  out="$BK/${d}__${br}__${sha}"
  mkdir -p "$out"
  git -C "$BASE/$d" archive --format=tar HEAD | tar -x -C "$out" 2>/dev/null
  echo "  $d @ $br/$sha  ->  backups/$TS/${d}__${br}__${sha}"
done

echo ""
echo "=== 2) git pull (fast-forward) + submodules ==="
for d in $REPOS; do
  [ -d "$BASE/$d/.git" ] || continue
  echo "-- $d --"
  before="$(git -C "$BASE/$d" rev-parse --short HEAD 2>/dev/null)"
  # Если HEAD отсоединён (выбрана версия/тег) — вернуться на основную ветку, иначе pull не сработает
  if ! git -C "$BASE/$d" symbolic-ref -q HEAD >/dev/null 2>&1; then
    def="$(git -C "$BASE/$d" rev-parse --abbrev-ref origin/HEAD 2>/dev/null | sed 's#^origin/##')"
    [ -z "$def" ] && def=main
    echo "   возврат на ветку $def (был выбран тег/версия)"
    git -C "$BASE/$d" checkout "$def" 2>&1 | sed 's/^/   /'
  fi
  git -C "$BASE/$d" pull --ff-only 2>&1 | sed 's/^/   /'
  git -C "$BASE/$d" submodule update --init --recursive 2>&1 | sed 's/^/   /'
  after="$(git -C "$BASE/$d" rev-parse --short HEAD 2>/dev/null)"
  if [ "$before" = "$after" ]; then echo "   (без изменений: $after)"; else echo "   обновлено: $before -> $after"; fi
done

echo ""
echo "Готово. Старые версии сохранены в: backups/$TS"
"""#
        do {
            try script.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        } catch { line(tr("log.writescriptfail").replacingOccurrences(of: "{e}", with: error.localizedDescription)) }
    }

    // MARK: источники ELF

    private func saveSources() {
        if let data = try? JSONEncoder().encode(sources) { d.set(data, forKey: "elfSources") }
    }

    // Поток git с выводом в лог (для clone/pull источника).
    private func streamGit(_ args: [String], done: @escaping () -> Void) {
        busy = true
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        let h = pipe.fileHandleForReading
        h.readabilityHandler = { fh in let dd = fh.availableData; if !dd.isEmpty, let s = String(data: dd, encoding: .utf8) { self.raw(s) } }
        p.terminationHandler = { _ in
            h.readabilityHandler = nil
            DispatchQueue.main.async { self.busy = false; done() }
        }
        do { try p.run() } catch { line("git: \(error.localizedDescription)"); busy = false; DispatchQueue.main.async { done() } }
    }

    private func sanitizeName(_ raw: String) -> String {
        var n = (raw as NSString).lastPathComponent
        if n.hasSuffix(".git") { n = String(n.dropLast(4)) }
        n = n.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        return n.isEmpty ? "source" : n
    }

    // Добавляет предустановленные источники, которых ещё не было. Удалённый пользователем
    // не возвращается: отслеживаем уже засеянные url в "builtinSeededURLs".
    func seedBuiltinSources() {
        var seeded = Set(d.stringArray(forKey: "builtinSeededURLs") ?? [])
        var changed = false

        // Миграция: форк PXVLOMUSIC/ShadowMountPlus-14.00 заменён официальным drakmor/ShadowMountPlus
        // (14.00–14.42). Один раз убираем старый предустановленный источник и его локальный кэш.
        if !d.bool(forKey: "migratedSMPofficial") {
            d.set(true, forKey: "migratedSMPofficial")
            let oldURL = "https://github.com/PXVLOMUSIC/ShadowMountPlus-14.00"
            if let idx = sources.firstIndex(where: { $0.url == oldURL && $0.builtin == true }) {
                let nm = sources[idx].name
                sources.remove(at: idx)
                try? FileManager.default.removeItem(atPath: baseDir + "/sources/" + nm)
                try? FileManager.default.removeItem(atPath: relCacheDir(nm))
                changed = true
            }
        }

        for b in BUILTIN_SOURCES {
            if seeded.contains(b.url) { continue }        // уже засеивали (возможно, потом удалён) — не трогаем
            seeded.insert(b.url)
            changed = true
            if sources.contains(where: { $0.url == b.url }) { continue }  // пользователь уже добавил такой же — не дублируем
            sources.append(b)
        }
        if changed {
            d.set(Array(seeded), forKey: "builtinSeededURLs")
            saveSources()
        }
    }

    // В фоне докачивает файлы предустановленных источников, у которых локально ещё ничего нет.
    // releaseOnly — только релизы (без клона репо); иначе обычный cloneSource (клон + релизы).
    func ensureBuiltinFiles() {
        let builtins = sources.filter { $0.builtin == true }
        guard !builtins.isEmpty else { return }
        DispatchQueue.global().async {
            for s in builtins {
                let cloneDir = self.baseDir + "/sources/" + s.name
                let hasClone = FileManager.default.fileExists(atPath: cloneDir + "/.git")
                let hasReleases = FileManager.default.fileExists(atPath: self.relCacheDir(s.name) + "/releases.json")
                if hasClone || hasReleases { continue }   // уже скачано — пропускаем
                if s.directURL != nil {
                    self.syncDirectSync(s)
                    DispatchQueue.main.async { self.refreshElf() }
                } else if s.releaseOnly == true {
                    self.syncReleasesSync(s)
                    DispatchQueue.main.async { self.refreshElf() }
                } else {
                    DispatchQueue.main.async { self.cloneSource(s) }   // cloneSource сам уходит в фон
                }
            }
        }
    }

    func addSource() {
        let url = newSourceURL.t
        guard !url.isEmpty else { line(tr("log.needurl")); return }
        guard url.hasPrefix("http://") || url.hasPrefix("https://") || url.hasPrefix("git@") else {
            line(tr("log.badurl")); return
        }
        guard !sources.contains(where: { $0.url == url }) else { line(tr("log.dupsource")); return }
        var name = sanitizeName(url)
        var i = 2
        while sources.contains(where: { $0.name == name }) { name = sanitizeName(url) + "-\(i)"; i += 1 }
        let s = ElfSource(id: UUID().uuidString, name: name, url: url, fw: newSourceFW.t)
        sources.append(s); saveSources()
        newSourceURL = ""; newSourceFW = ""
        cloneSource(s)
    }

    // MARK: релизы GitHub как источник payload-ов (версии = релизы)

    // "owner/repo" из git-URL (https://github.com/o/r(.git) или git@github.com:o/r.git)
    func repoFromURL(_ url: String) -> String? {
        var u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard u.lowercased().contains("github.com") else { return nil }
        if u.hasSuffix(".git") { u = String(u.dropLast(4)) }
        guard let r = u.range(of: "github.com") else { return nil }
        var tail = String(u[r.upperBound...])
        while let c = tail.first, c == "/" || c == ":" { tail.removeFirst() }
        let parts = tail.split(separator: "/")
        return parts.count >= 2 ? parts[0] + "/" + parts[1] : nil
    }

    func relCacheDir(_ name: String) -> String { baseDir + "/.releases-cache/" + name }

    // releases.json: [{"tag","date","name","assets":[{"name","url"}]}] — только payload-ассеты, новые релизы первыми
    func readReleases(_ name: String) -> [[String: Any]] {
        let p = relCacheDir(name) + "/releases.json"
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: p)),
              let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return [] }
        return arr
    }

    // Синхронно (вызывать с фонового потока): тянем список релизов, пишем releases.json, качаем последний payload.
    func syncReleasesSync(_ s: ElfSource) {
        guard let repo = repoFromURL(s.url) else { return }
        DispatchQueue.main.async { self.line(self.tr("log.relfetch").replacingOccurrences(of: "{n}", with: s.name)) }
        let api = "https://api.github.com/repos/\(repo)/releases?per_page=30"
        let r = runCmd("/usr/bin/curl", ["-sL", "-H", "User-Agent: KrakenHelper",
                                         "-H", "Accept: application/vnd.github+json", api])
        guard let data = r.out.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            DispatchQueue.main.async { self.line(self.tr("log.relnone").replacingOccurrences(of: "{n}", with: s.name)) }
            return
        }
        var out: [[String: Any]] = []
        for rel in arr {
            guard let tag = rel["tag_name"] as? String else { continue }
            let date = String((rel["published_at"] as? String ?? "").prefix(10))
            let relName = (rel["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tag
            var assetsOut: [[String: String]] = []
            var zipsOut: [[String: String]] = []
            if let assets = rel["assets"] as? [[String: Any]] {
                for a in assets {
                    guard let name = a["name"] as? String,
                          let url = a["browser_download_url"] as? String else { continue }
                    if self.isPayload(name) { assetsOut.append(["name": name, "url": url]) }
                    else if name.lowercased().hasSuffix(".zip") { zipsOut.append(["name": name, "url": url]) }
                }
            }
            // релиз, где payload лежит только внутри .zip (напр. ShadowMountPlus beta13), тоже оставляем —
            // для последнего релиза развернём архив ниже.
            if !assetsOut.isEmpty || !zipsOut.isEmpty {
                var rec: [String: Any] = ["tag": tag, "date": date, "name": relName, "assets": assetsOut]
                if !zipsOut.isEmpty { rec["zips"] = zipsOut }
                out.append(rec)
            }
        }
        let dir = relCacheDir(s.name)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        // Разворачиваем .zip последнего релиза: достаём из него .elf/.bin в кэш, чтобы payload был
        // готов к отправке (напр. ShadowMountPlus beta13 выкладывается только архивом).
        if var latest = out.first, let tag = latest["tag"] as? String,
           let zips = latest["zips"] as? [[String: String]], !zips.isEmpty {
            var assetsOut = (latest["assets"] as? [[String: String]]) ?? []
            for z in zips {
                guard let zurl = z["url"] else { continue }
                DispatchQueue.main.async {
                    self.line(self.tr("log.reldl").replacingOccurrences(of: "{f}", with: z["name"] ?? "zip")
                                .replacingOccurrences(of: "{v}", with: tag))
                }
                for pl in self.extractPayloadsFromZip(url: zurl, tag: tag, destDir: dir)
                where !assetsOut.contains(where: { $0["name"] == pl }) {
                    assetsOut.append(["name": pl, "url": zurl])   // url=.zip — пометка «уже распаковано»
                }
            }
            latest["assets"] = assetsOut
            latest["zips"] = nil
            out[0] = latest
        }

        if let jd = try? JSONSerialization.data(withJSONObject: out) {
            try? jd.write(to: URL(fileURLWithPath: dir + "/releases.json"))
        }
        if out.isEmpty {
            DispatchQueue.main.async { self.line(self.tr("log.relnone").replacingOccurrences(of: "{n}", with: s.name)) }
            return
        }
        DispatchQueue.main.async {
            self.line(self.tr("log.relfound").replacingOccurrences(of: "{n}", with: s.name)
                        .replacingOccurrences(of: "{c}", with: "\(out.count)"))
        }
        // качаем payload-ы последнего релиза, чтобы они были готовы к отправке офлайн
        if let latest = out.first, let tag = latest["tag"] as? String,
           let assets = latest["assets"] as? [[String: String]] {
            for a in assets {
                guard let name = a["name"], let url = a["url"] else { continue }
                if url.lowercased().hasSuffix(".zip") { continue }   // payload уже извлечён из архива выше
                let dest = dir + "/" + tag + "-" + name
                if FileManager.default.fileExists(atPath: dest), self.fileSize(dest) > 0 { continue }
                DispatchQueue.main.async {
                    self.line(self.tr("log.reldl").replacingOccurrences(of: "{f}", with: name)
                                .replacingOccurrences(of: "{v}", with: tag))
                }
                _ = runCmd("/usr/bin/curl", ["-sL", "-H", "User-Agent: KrakenHelper", "-o", dest, url])
            }
        }
    }

    // Источник-«прямой файл»: не релиз GitHub и не клон репо. Тянем один закреплённый на коммите
    // raw-payload (точные проверенные байты) и оформляем его синтетическим релизом в releases.json,
    // чтобы refreshElf (секция 2b) показал его обычной версией-payload, готовой к отправке офлайн.
    func syncDirectSync(_ s: ElfSource) {
        guard let url = s.directURL else { return }
        let fname = (url as NSString).lastPathComponent
        guard isPayload(fname) else { return }
        let tag = s.directTag ?? "pinned"
        let dir = relCacheDir(s.name)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        DispatchQueue.main.async { self.line(self.tr("log.relfetch").replacingOccurrences(of: "{n}", with: s.name)) }
        let dest = dir + "/" + tag + "-" + fname
        if !(FileManager.default.fileExists(atPath: dest) && fileSize(dest) > 0) {
            DispatchQueue.main.async {
                self.line(self.tr("log.reldl").replacingOccurrences(of: "{f}", with: fname)
                            .replacingOccurrences(of: "{v}", with: tag))
            }
            _ = runCmd("/usr/bin/curl", ["-sL", "-H", "User-Agent: KrakenHelper", "-o", dest, url])
        }
        guard fileSize(dest) > 0 else {
            DispatchQueue.main.async { self.line(self.tr("log.relnone").replacingOccurrences(of: "{n}", with: s.name)) }
            return
        }
        let rec: [String: Any] = ["tag": tag, "date": "", "name": s.name,
                                  "assets": [["name": fname, "url": url]]]
        if let jd = try? JSONSerialization.data(withJSONObject: [rec]) {
            try? jd.write(to: URL(fileURLWithPath: dir + "/releases.json"))
        }
        DispatchQueue.main.async {
            self.line(self.tr("log.relfound").replacingOccurrences(of: "{n}", with: s.name)
                        .replacingOccurrences(of: "{c}", with: "1"))
        }
    }

    // Безопасно разворачивает .zip релиза во временную изолированную папку и копирует найденные
    // payload-ы (.elf/.bin) в destDir как "<tag>-<имя>". Берём только basename — защита от zip-slip
    // (вложенные пути архива игнорируем). Возвращает имена скопированных payload-ов.
    func extractPayloadsFromZip(url: String, tag: String, destDir: String) -> [String] {
        let tmp = NSTemporaryDirectory() + "kh-zip-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let zipPath = tmp + "/archive.zip"
        _ = runCmd("/usr/bin/curl", ["-sL", "-H", "User-Agent: KrakenHelper", "-o", zipPath, url])
        guard fileSize(zipPath) > 0 else { return [] }
        let ex = tmp + "/x"
        try? FileManager.default.createDirectory(atPath: ex, withIntermediateDirectories: true)
        _ = runCmd("/usr/bin/ditto", ["-x", "-k", zipPath, ex])   // ditto: штатная распаковка macOS
        var names: [String] = []
        if let en = FileManager.default.enumerator(atPath: ex) {
            for case let rel as String in en {
                let base = (rel as NSString).lastPathComponent
                guard isPayload(base) else { continue }
                let dest = destDir + "/" + tag + "-" + base   // только basename, без путей из архива
                try? FileManager.default.removeItem(atPath: dest)
                try? FileManager.default.copyItem(atPath: ex + "/" + rel, toPath: dest)
                if fileSize(dest) > 0 { names.append(base) }
            }
        }
        return names
    }

    func cloneSource(_ s: ElfSource) {
        if s.directURL != nil {   // прямой файл — не клонируем монорепо, тянем закреплённый payload
            DispatchQueue.global().async { self.syncDirectSync(s); DispatchQueue.main.async { self.refreshElf() } }
            return
        }
        let dir = baseDir + "/sources"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let dest = dir + "/" + s.name
        let after: () -> Void = { DispatchQueue.global().async { self.syncReleasesSync(s); DispatchQueue.main.async { self.refreshElf() } } }
        if FileManager.default.fileExists(atPath: dest + "/.git") {
            line(tr("log.updsource").replacingOccurrences(of: "{n}", with: s.name))
            streamGit(["-C", dest, "pull", "--ff-only"], done: after)
        } else {
            line(tr("log.dlsource").replacingOccurrences(of: "{n}", with: s.name))
            streamGit(["-C", dir, "clone", s.url, s.name], done: after)
        }
    }

    func removeSource(_ id: String) {
        guard let s = sources.first(where: { $0.id == id }) else { return }
        sources.removeAll { $0.id == id }; saveSources()
        let dest = baseDir + "/sources/" + s.name
        try? FileManager.default.removeItem(atPath: dest)
        line(tr("log.delsource").replacingOccurrences(of: "{n}", with: s.name))
        refreshElf()
    }

    func updateAllSources() {
        guard !sources.isEmpty else { line(tr("log.nosources")); return }
        let dir = baseDir + "/sources"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let list = sources
        busy = true; line(tr("log.updsources"))
        DispatchQueue.global().async {
            for s in list {
                if s.directURL != nil { self.syncDirectSync(s); continue }   // прямой файл — без git
                let dest = dir + "/" + s.name
                if FileManager.default.fileExists(atPath: dest + "/.git") {
                    self.line("— \(s.name)")
                    self.raw(runCmd("/usr/bin/git", ["-C", dest, "pull", "--ff-only"]).out)
                } else {
                    self.line("— " + self.tr("log.cloning").replacingOccurrences(of: "{n}", with: s.name))
                    self.raw(runCmd("/usr/bin/git", ["-C", dir, "clone", s.url, s.name]).out)
                }
                self.syncReleasesSync(s)
            }
            DispatchQueue.main.async { self.busy = false; self.line(self.tr("log.sourcesupd")); self.refreshElf() }
        }
    }

    // MARK: отправка ELF

    func sendFile(_ url: URL) {
        let ps5 = ps5IP.t; guard !ps5.isEmpty else { line(tr("log.needip")); return }
        busy = true
        DispatchQueue.global().async { self.sendOne(ps5: ps5, url: url); DispatchQueue.main.async { self.busy = false } }
    }

    func sendFolder(_ dir: URL) {
        let ps5 = ps5IP.t; guard !ps5.isEmpty else { line(tr("log.needip")); return }
        let dl = Double(delay) ?? 3.0
        busy = true
        DispatchQueue.global().async {
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
                .filter { $0.pathExtension.lowercased() == "elf" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
            if files.isEmpty { self.line(self.tr("log.noelf").replacingOccurrences(of: "{d}", with: dir.path)) }
            else { self.line(self.tr("log.foundelf").replacingOccurrences(of: "{n}", with: "\(files.count)").replacingOccurrences(of: "{d}", with: "\(dl)")) }
            for (i, f) in files.enumerated() {
                self.line("[\(i+1)/\(files.count)] \(f.lastPathComponent)")
                self.sendOne(ps5: ps5, url: f)
                if i < files.count - 1 {
                    self.line("  " + self.tr("log.waitport"))
                    var w = 0.0
                    while w < max(dl, 1.0) + 10 { if Net.probe(ps5, self.portNum, timeout: 0.4) { break }; Thread.sleep(forTimeInterval: 0.5); w += 0.5 }
                    Thread.sleep(forTimeInterval: dl)
                }
            }
            self.line(self.tr("log.done"))
            DispatchQueue.main.async { self.busy = false }
        }
    }

    private func sendOne(ps5: String, url: URL) {
        guard let data = try? Data(contentsOf: url) else { line("  " + tr("log.readfail").replacingOccurrences(of: "{f}", with: url.lastPathComponent)); return }
        let port = portNum
        line("  " + tr("log.connecting").replacingOccurrences(of: "{addr}", with: "\(ps5):\(port)").replacingOccurrences(of: "{n}", with: "\(data.count)"))
        guard let fd = Net.connect(ps5, port, timeout: 8) else { line("  ❌ " + tr("log.noconn").replacingOccurrences(of: "{addr}", with: "\(ps5):\(port)")); return }
        let sent = Net.sendAll(fd, data); close(fd)
        if sent == data.count { line("  ✅ " + tr("log.sent").replacingOccurrences(of: "{n}", with: "\(sent)").replacingOccurrences(of: "{f}", with: url.lastPathComponent)) }
        else { line("  ❌ " + tr("log.sendfail").replacingOccurrences(of: "{a}", with: "\(sent)").replacingOccurrences(of: "{b}", with: "\(data.count)")) }
    }
}

// MARK: - Локализация

enum Lang: String, CaseIterable, Identifiable {
    case en, es, pt, ru, uk
    var id: String { rawValue }
    var title: String {
        switch self { case .en: return "English"; case .es: return "Español"; case .pt: return "Português"; case .ru: return "Русский"; case .uk: return "Українська" }
    }
    var flag: String {
        switch self { case .en: return "🇬🇧"; case .es: return "🇪🇸"; case .pt: return "🇵🇹"; case .ru: return "🇷🇺"; case .uk: return "🇺🇦" }
    }
}

func loc(_ k: String, _ l: Lang) -> String { LOC[k]?[l] ?? LOC[k]?[.en] ?? k }

let LOC: [String: [Lang: String]] = [
  "log.checkver": [.en:"Checking the latest Kraken version on GitHub…", .es:"Comprobando la última versión de Kraken en GitHub…", .pt:"Verificando a última versão do Kraken no GitHub…", .ru:"Проверяю последнюю версию Kraken на GitHub…", .uk:"Перевіряю останню версію Kraken на GitHub…"],
  "log.net": [.en:"Network: {e}", .es:"Red: {e}", .pt:"Rede: {e}", .ru:"Сеть: {e}", .uk:"Мережа: {e}"],
  "log.latestver": [.en:"Latest version on GitHub: {v}", .es:"Última versión en GitHub: {v}", .pt:"Última versão no GitHub: {v}", .ru:"Последняя версия на GitHub: {v}", .uk:"Остання версія на GitHub: {v}"],
  "log.noverlist": [.en:"Couldn't fetch the version list (no tags or no network).", .es:"No se pudo obtener la lista de versiones (sin etiquetas o sin red).", .pt:"Não foi possível obter a lista de versões (sem tags ou sem rede).", .ru:"Не удалось получить список версий (нет тегов или нет сети).", .uk:"Не вдалося отримати список версій (немає тегів або немає мережі)."],
  "log.needip": [.en:"Enter the PS5 IP", .es:"Indica la IP de la PS5", .pt:"Informe o IP do PS5", .ru:"Укажите IP PS5", .uk:"Вкажіть IP PS5"],
  "log.needpick": [.en:"Check at least one payload", .es:"Marca al menos un payload", .pt:"Marque pelo menos um payload", .ru:"Отметьте хотя бы один payload галочкой", .uk:"Позначте хоча б один payload"],
  "log.sendingn": [.en:"Sending {n} payload(s) in order (pause {d}s):", .es:"Enviando {n} payload(s) en orden (pausa {d}s):", .pt:"Enviando {n} payload(s) em ordem (pausa {d}s):", .ru:"Отправляю {n} payload(ов) по порядку (пауза {d}с):", .uk:"Надсилаю {n} payload(ів) по черзі (пауза {d}с):"],
  "log.fetchfail": [.en:"couldn't fetch {f}", .es:"no se pudo obtener {f}", .pt:"não foi possível obter {f}", .ru:"не удалось получить {f}", .uk:"не вдалося отримати {f}"],
  "log.waitport": [.en:"waiting for the port to reopen…", .es:"esperando a que el puerto se reabra…", .pt:"aguardando a porta reabrir…", .ru:"жду переоткрытия порта…", .uk:"чекаю на повторне відкриття порту…"],
  "log.done": [.en:"Done.", .es:"Listo.", .pt:"Pronto.", .ru:"Готово.", .uk:"Готово."],
  "log.nohostpy": [.en:"host.py not found in: {d}", .es:"host.py no encontrado en: {d}", .pt:"host.py não encontrado em: {d}", .ru:"host.py не найден в: {d}", .uk:"host.py не знайдено в: {d}"],
  "log.autoneedip": [.en:"Auto-Jailbreak/Auto-HEN need the PS5 IP — set it in the “Connect PS5” step. Without the auto modes the host can run without an IP.", .es:"Auto-Jailbreak/Auto-HEN necesitan la IP de la PS5: indícala en el paso «Conectar PS5». Sin los modos automáticos el host puede ejecutarse sin IP.", .pt:"Auto-Jailbreak/Auto-HEN precisam do IP do PS5 — informe-o na etapa «Conectar PS5». Sem os modos automáticos o host pode rodar sem IP.", .ru:"Для Auto-Jailbreak/Auto-HEN нужен IP PS5 — укажите его в шаге «Подключить PS5». Без авто-режимов хост можно запускать и без IP.", .uk:"Для Auto-Jailbreak/Auto-HEN потрібен IP PS5 — вкажіть його в кроці «Підключити PS5». Без авто-режимів хост можна запускати й без IP."],
  "log.starthost": [.en:"Starting host.py in Terminal (enter the sudo password in the Terminal window).", .es:"Iniciando host.py en Terminal (escribe la contraseña sudo en la ventana de Terminal).", .pt:"Iniciando host.py no Terminal (digite a senha sudo na janela do Terminal).", .ru:"Запускаю host.py в Terminal (пароль sudo введите в окне Terminal).", .uk:"Запускаю host.py у Terminal (пароль sudo введіть у вікні Terminal)."],
  "log.prepfail": [.en:"Couldn't prepare launch: {e}", .es:"No se pudo preparar el inicio: {e}", .pt:"Não foi possível preparar a execução: {e}", .ru:"Не удалось подготовить запуск: {e}", .uk:"Не вдалося підготувати запуск: {e}"],
  "log.termfail": [.en:"Couldn't open Terminal: {e}", .es:"No se pudo abrir Terminal: {e}", .pt:"Não foi possível abrir o Terminal: {e}", .ru:"Не удалось открыть Terminal: {e}", .uk:"Не вдалося відкрити Terminal: {e}"],
  "log.stophost": [.en:"Stopping host.py (admin password required)…", .es:"Deteniendo host.py (se requiere contraseña de administrador)…", .pt:"Parando host.py (senha de administrador necessária)…", .ru:"Останавливаю host.py (нужен пароль администратора)…", .uk:"Зупиняю host.py (потрібен пароль адміністратора)…"],
  "log.stopfail": [.en:"Couldn't stop: {e}", .es:"No se pudo detener: {e}", .pt:"Não foi possível parar: {e}", .ru:"Не удалось остановить: {e}", .uk:"Не вдалося зупинити: {e}"],
  "log.stopped": [.en:"host.py stopped (if it was running).", .es:"host.py detenido (si estaba en ejecución).", .pt:"host.py parado (se estava em execução).", .ru:"host.py остановлен (если был запущен).", .uk:"host.py зупинено (якщо був запущений)."],
  "log.noupdscript": [.en:"update_repos.sh not found in: {d}", .es:"update_repos.sh no encontrado en: {d}", .pt:"update_repos.sh não encontrado em: {d}", .ru:"update_repos.sh не найден в: {d}", .uk:"update_repos.sh не знайдено в: {d}"],
  "log.updrepos": [.en:"Updating repositories (backup → git pull)…", .es:"Actualizando repositorios (copia de seguridad → git pull)…", .pt:"Atualizando repositórios (backup → git pull)…", .ru:"Обновление репозиториев (бэкап → git pull)…", .uk:"Оновлення репозиторіїв (бекап → git pull)…"],
  "log.updfail": [.en:"Couldn't start the update: {e}", .es:"No se pudo iniciar la actualización: {e}", .pt:"Não foi possível iniciar a atualização: {e}", .ru:"Не запустить обновление: {e}", .uk:"Не вдалося запустити оновлення: {e}"],
  "log.writescriptfail": [.en:"Couldn't write update_repos.sh: {e}", .es:"No se pudo escribir update_repos.sh: {e}", .pt:"Não foi possível gravar update_repos.sh: {e}", .ru:"Не удалось записать update_repos.sh: {e}", .uk:"Не вдалося записати update_repos.sh: {e}"],
  "log.needurl": [.en:"Enter the repository git URL", .es:"Indica la URL git del repositorio", .pt:"Informe a URL git do repositório", .ru:"Укажите git-URL репозитория", .uk:"Вкажіть git-URL репозиторію"],
  "log.badurl": [.en:"This doesn't look like a git URL (needs http(s):// or git@)", .es:"Esto no parece una URL git (necesita http(s):// o git@)", .pt:"Isto não parece uma URL git (precisa de http(s):// ou git@)", .ru:"Похоже, это не git-URL (нужен http(s):// или git@)", .uk:"Схоже, це не git-URL (потрібен http(s):// або git@)"],
  "log.dupsource": [.en:"This repository is already added", .es:"Este repositorio ya está añadido", .pt:"Este repositório já foi adicionado", .ru:"Этот репозиторий уже добавлен", .uk:"Цей репозиторій вже додано"],
  "log.updsource": [.en:"Updating source {n}…", .es:"Actualizando la fuente {n}…", .pt:"Atualizando a fonte {n}…", .ru:"Обновляю источник {n}…", .uk:"Оновлюю джерело {n}…"],
  "log.dlsource": [.en:"Downloading source {n}…", .es:"Descargando la fuente {n}…", .pt:"Baixando a fonte {n}…", .ru:"Скачиваю источник {n}…", .uk:"Завантажую джерело {n}…"],
  "log.delsource": [.en:"Source removed: {n}", .es:"Fuente eliminada: {n}", .pt:"Fonte removida: {n}", .ru:"Источник удалён: {n}", .uk:"Джерело видалено: {n}"],
  "log.nosources": [.en:"No sources added", .es:"No hay fuentes añadidas", .pt:"Nenhuma fonte adicionada", .ru:"Нет добавленных источников", .uk:"Немає доданих джерел"],
  "log.updsources": [.en:"Updating sources…", .es:"Actualizando fuentes…", .pt:"Atualizando fontes…", .ru:"Обновляю источники…", .uk:"Оновлюю джерела…"],
  "log.cloning": [.en:"{n}: cloning", .es:"{n}: clonando", .pt:"{n}: clonando", .ru:"{n}: клонирую", .uk:"{n}: клоную"],
  "log.sourcesupd": [.en:"Sources updated.", .es:"Fuentes actualizadas.", .pt:"Fontes atualizadas.", .ru:"Источники обновлены.", .uk:"Джерела оновлено."],
  "log.relfetch": [.en:"Checking GitHub releases of {n}…", .es:"Comprobando los releases de GitHub de {n}…", .pt:"Verificando os releases do GitHub de {n}…", .ru:"Проверяю релизы GitHub у {n}…", .uk:"Перевіряю релізи GitHub у {n}…"],
  "log.relfound": [.en:"{n}: {c} release(s) with payloads", .es:"{n}: {c} release(s) con payloads", .pt:"{n}: {c} release(s) com payloads", .ru:"{n}: релизов с payload-ами — {c}", .uk:"{n}: релізів із payload-ами — {c}"],
  "log.relnone": [.en:"{n}: no releases with .elf/.bin (source-code repo?)", .es:"{n}: sin releases con .elf/.bin (¿repo de código?)", .pt:"{n}: sem releases com .elf/.bin (repo de código?)", .ru:"{n}: релизов с .elf/.bin нет (репозиторий исходников?)", .uk:"{n}: релізів із .elf/.bin немає (репозиторій вихідників?)"],
  "log.reldl": [.en:"Downloading {f} ({v})…", .es:"Descargando {f} ({v})…", .pt:"Baixando {f} ({v})…", .ru:"Скачиваю {f} ({v})…", .uk:"Завантажую {f} ({v})…"],
  "log.noelf": [.en:"No .elf in the folder: {d}", .es:"No hay .elf en la carpeta: {d}", .pt:"Nenhum .elf na pasta: {d}", .ru:"В папке нет .elf: {d}", .uk:"У теці немає .elf: {d}"],
  "log.foundelf": [.en:"Found {n} .elf, sending one by one (delay {d}s):", .es:"Encontrados {n} .elf, enviando uno por uno (retraso {d}s):", .pt:"Encontrados {n} .elf, enviando um a um (atraso {d}s):", .ru:"Нашёл {n} .elf, отправляю по очереди (задержка {d}с):", .uk:"Знайдено {n} .elf, надсилаю по черзі (затримка {d}с):"],
  "log.readfail": [.en:"Couldn't read file: {f}", .es:"No se pudo leer el archivo: {f}", .pt:"Não foi possível ler o arquivo: {f}", .ru:"Не прочитать файл: {f}", .uk:"Не вдалося прочитати файл: {f}"],
  "log.connecting": [.en:"Connecting {addr} … ({n} bytes)", .es:"Conectando {addr} … ({n} bytes)", .pt:"Conectando {addr} … ({n} bytes)", .ru:"Подключаюсь {addr} … ({n} байт)", .uk:"Підключаюся {addr} … ({n} байт)"],
  "log.noconn": [.en:"No connection {addr} (run Jailbreak)", .es:"Sin conexión {addr} (ejecuta Jailbreak)", .pt:"Sem conexão {addr} (faça o Jailbreak)", .ru:"Нет соединения {addr} (сделайте Jailbreak)", .uk:"Немає з'єднання {addr} (зробіть Jailbreak)"],
  "log.sent": [.en:"Sent {n} bytes: {f}", .es:"Enviados {n} bytes: {f}", .pt:"Enviados {n} bytes: {f}", .ru:"Отправлено {n} байт: {f}", .uk:"Надіслано {n} байт: {f}"],
  "log.sendfail": [.en:"Send error ({a}/{b})", .es:"Error de envío ({a}/{b})", .pt:"Erro de envio ({a}/{b})", .ru:"Ошибка отправки ({a}/{b})", .uk:"Помилка надсилання ({a}/{b})"],
  "nav.connect": [.en:"Connection", .es:"Conexión", .pt:"Conexão", .ru:"Подключение", .uk:"Підключення"],
  "nav.elf": [.en:"Load ELF", .es:"Cargar ELF", .pt:"Carregar ELF", .ru:"Загрузка ELF", .uk:"Завантаження ELF"],
  "nav.sources": [.en:"Sources", .es:"Fuentes", .pt:"Fontes", .ru:"Источники", .uk:"Джерела"],
  "nav.versions": [.en:"Versions", .es:"Versiones", .pt:"Versões", .ru:"Версии", .uk:"Версії"],
  "nav.jb": [.en:"Jailbreaks", .es:"Jailbreaks", .pt:"Jailbreaks", .ru:"Джейлы", .uk:"Джейли"],
  "nav.jail": [.en:"Jailbreak", .es:"Jailbreak", .pt:"Jailbreak", .ru:"Джейл", .uk:"Джейл"],
  "nav.tools": [.en:"Tools", .es:"Herramientas", .pt:"Ferramentas", .ru:"Инструменты", .uk:"Інструменти"],
  "nav.settings": [.en:"Settings", .es:"Ajustes", .pt:"Ajustes", .ru:"Настройки", .uk:"Налаштування"],
  "jail.pick": [.en:"Choose your jailbreak", .es:"Elige tu jailbreak", .pt:"Escolha o seu jailbreak", .ru:"Выбери джейл", .uk:"Обери джейл"],
  "jail.pick.sub": [.en:"Pick the one for your firmware — then just follow the steps below.", .es:"Elige el de tu firmware — luego sigue los pasos de abajo.", .pt:"Escolha o do seu firmware — depois siga os passos abaixo.", .ru:"Выбери под свою прошивку — дальше просто по шагам ниже.", .uk:"Обери під свою прошивку — далі просто за кроками нижче."],
  "jail.payload.title": [.en:"Send the payloads", .es:"Envía los payloads", .pt:"Envie os payloads", .ru:"Отправить пейлоады", .uk:"Надіслати пейлоади"],
  "jail.payload.sub": [.en:"Tick the ELF and send them to the console in order.", .es:"Marca los ELF y envíalos a la consola en orden.", .pt:"Marque os ELF e envie-os ao console em ordem.", .ru:"Отметь ELF и отправь их на консоль по порядку.", .uk:"Познач ELF і надішли їх на консоль по черзі."],
  "jail.locked": [.en:"Available after the exploit opens port 9021.", .es:"Disponible cuando el exploit abra el puerto 9021.", .pt:"Disponível quando o exploit abrir a porta 9021.", .ru:"Станет доступно, когда эксплойт откроет порт 9021.", .uk:"Стане доступним, коли експлойт відкриє порт 9021."],
  "elnino.s1.title": [.en:"Set the DNS on the console", .es:"Configura el DNS en la consola", .pt:"Defina o DNS no console", .ru:"Поставь DNS на консоли", .uk:"Постав DNS на консолі"],
  "elnino.s2.title": [.en:"Open the page in the console browser", .es:"Abre la página en el navegador de la consola", .pt:"Abra a página no navegador do console", .ru:"Открой страницу в браузере консоли", .uk:"Відкрий сторінку в браузері консолі"],
  "elnino.s2.sub": [.en:"After the DNS is set and the connection tested, open this address on the PS5.", .es:"Tras configurar el DNS y probar la conexión, abre esta dirección en la PS5.", .pt:"Depois de definir o DNS e testar a conexão, abra este endereço no PS5.", .ru:"После установки DNS и проверки соединения открой этот адрес на PS5.", .uk:"Після встановлення DNS і перевірки з’єднання відкрий цю адресу на PS5."],
  "elnino.run.title": [.en:"On the console:", .es:"En la consola:", .pt:"No console:", .ru:"На консоли:", .uk:"На консолі:"],
  "elnino.run.1": [.en:"Open Settings → User’s Guide — with the DNS set this opens the browser, not the manual.", .es:"Abre Ajustes → Guía del usuario — con el DNS puesto, esto abre el navegador, no el manual.", .pt:"Abra Configurações → Guia do usuário — com o DNS definido, isto abre o navegador, não o manual.", .ru:"Открой Настройки → Руководство пользователя — с заданным DNS откроется браузер, а не справка.", .uk:"Відкрий Налаштування → Посібник користувача — із заданим DNS відкриється браузер, а не довідка."],
  "elnino.run.2": [.en:"In that browser go to the address above. The chain starts on its own — watch the on-screen Logs panel.", .es:"En ese navegador ve a la dirección de arriba. La cadena arranca sola — observa el panel de Logs en pantalla.", .pt:"Nesse navegador acesse o endereço acima. A cadeia inicia sozinha — acompanhe o painel de Logs na tela.", .ru:"В этом браузере перейди по адресу выше. Цепочка запустится сама — следи за панелью Logs на экране.", .uk:"У цьому браузері перейди за адресою вище. Ланцюг запуститься сам — стеж за панеллю Logs на екрані."],
  "elnino.run.3": [.en:"Nothing to do on the Mac. If it stalls or errors, reload the page and let it run again.", .es:"Nada que hacer en el Mac. Si se cuelga o falla, recarga la página y déjala correr de nuevo.", .pt:"Nada a fazer no Mac. Se travar ou der erro, recarregue a página e deixe rodar de novo.", .ru:"На Mac делать нечего. Если зависло или ошибка — перезагрузи страницу и дай отработать снова.", .uk:"На Mac робити нічого. Якщо зависло чи помилка — перезавантаж сторінку й дай відпрацювати знову."],
  "tools.sub": [.en:"Custom ELF sources and exploit version backups.", .es:"Fuentes de ELF propias y copias de versiones del exploit.", .pt:"Fontes de ELF próprias e backups de versões do exploit.", .ru:"Свои источники ELF и бэкапы версий эксплойта.", .uk:"Власні джерела ELF і бекапи версій експлойта."],
  "settings.title": [.en:"Settings", .es:"Ajustes", .pt:"Ajustes", .ru:"Настройки", .uk:"Налаштування"],
  "settings.sub": [.en:"Jailbreak files, folders and app updates.", .es:"Archivos del jailbreak, carpetas y actualizaciones de la app.", .pt:"Arquivos do jailbreak, pastas e atualizações do app.", .ru:"Файлы джейла, папки и обновления приложения.", .uk:"Файли джейла, папки та оновлення застосунку."],
  "jb.title": [.en:"Jailbreaks", .es:"Jailbreaks", .pt:"Jailbreaks", .ru:"Джейлбрейки", .uk:"Джейлбрейки"],
  "jb.sub": [.en:"Pick the jailbreak for your firmware. New ones are added here as they are released.", .es:"Elige el jailbreak para tu firmware. Los nuevos se añaden aquí al salir.", .pt:"Escolha o jailbreak para o seu firmware. Novos são adicionados aqui quando lançados.", .ru:"Выбери джейл под свою прошивку. Новые добавляем сюда по мере выхода.", .uk:"Обери джейл під свою прошивку. Нові додаємо сюди в міру виходу."],
  "jb.more": [.en:"More jailbreaks will appear here in updates. You can also add your own ELF repos on the Sources tab.", .es:"Aparecerán más jailbreaks en las actualizaciones. También puedes añadir tus repos ELF en Fuentes.", .pt:"Mais jailbreaks aparecerão nas atualizações. Você também pode adicionar seus repos ELF em Fontes.", .ru:"Новые джейлы появятся здесь в обновлениях. Свои репозитории с ELF можно добавить на вкладке «Источники».", .uk:"Нові джейли з’являться тут в оновленнях. Власні репозиторії з ELF можна додати на вкладці «Джерела»."],
  "jb.tag.elf": [.en:"ELF · host.py", .es:"ELF · host.py", .pt:"ELF · host.py", .ru:"ELF · host.py", .uk:"ELF · host.py"],
  "jb.tag.dns": [.en:"DNS · browser", .es:"DNS · navegador", .pt:"DNS · navegador", .ru:"DNS · браузер", .uk:"DNS · браузер"],
  "jb.active": [.en:"Active", .es:"Activo", .pt:"Ativo", .ru:"Активен", .uk:"Активний"],
  "jb.select": [.en:"Select", .es:"Elegir", .pt:"Selecionar", .ru:"Выбрать", .uk:"Обрати"],
  "jb.goto.connect": [.en:"Go to Connect", .es:"Ir a Conectar", .pt:"Ir para Conectar", .ru:"Перейти к подключению", .uk:"Перейти до підключення"],
  "jb.dns.label": [.en:"DNS", .es:"DNS", .pt:"DNS", .ru:"DNS", .uk:"DNS"],
  "jb.url.label": [.en:"URL", .es:"URL", .pt:"URL", .ru:"URL", .uk:"URL"],
  "jb.open.page": [.en:"Open page", .es:"Abrir página", .pt:"Abrir página", .ru:"Открыть страницу", .uk:"Відкрити сторінку"],
  "jb.copy": [.en:"Copy", .es:"Copiar", .pt:"Copiar", .ru:"Копировать", .uk:"Копіювати"],
  "jb.dns.steps": [.en:"On the console: Settings → Network → Set Up Internet Connection → edit → set Primary DNS to the value above, then open the URL in the console browser.", .es:"En la consola: Ajustes → Red → Configurar conexión → editar → DNS primario con el valor de arriba, luego abre la URL en el navegador de la consola.", .pt:"No console: Configurações → Rede → Configurar conexão → editar → DNS primário com o valor acima, depois abra a URL no navegador do console.", .ru:"На консоли: Настройки → Сеть → Настроить подключение к интернету → изменить → Основной DNS = значение выше, затем открой этот адрес в браузере консоли.", .uk:"На консолі: Налаштування → Мережа → Налаштувати підключення → змінити → Основний DNS = значення вище, потім відкрий цю адресу в браузері консолі."],
  "jb.kraken.note": [.en:"Classic method: the Mac serves host.py, then ELF payloads are sent to port 9021. Set it up on the Connect tab.", .es:"Método clásico: el Mac sirve host.py y envía los ELF al puerto 9021. Configúralo en la pestaña Conectar.", .pt:"Método clássico: o Mac serve host.py e envia os ELF para a porta 9021. Configure na aba Conectar.", .ru:"Классический метод: Mac раздаёт host.py, затем ELF отправляются на порт 9021. Настройка — на вкладке «Подключение».", .uk:"Класичний метод: Mac роздає host.py, потім ELF надсилаються на порт 9021. Налаштування — на вкладці «Підключення»."],
  "jb.elnino.note": [.en:"DNS/URL are from public sources and not hand-verified. The DNS routes console traffic through a third-party server, and fake copies circulate — use only BreadJS's official source. Reports are mixed; 14.42 is unsupported — do not update.", .es:"El DNS/URL provienen de fuentes públicas sin verificar a mano. El DNS enruta el tráfico de la consola por un servidor de terceros y circulan copias falsas — usa solo la fuente oficial de BreadJS. Los reportes son mixtos; 14.42 no es compatible — no actualices.", .pt:"DNS/URL vêm de fontes públicas e não foram verificados manualmente. O DNS roteia o tráfego do console por um servidor de terceiros e há cópias falsas — use apenas a fonte oficial da BreadJS. Relatos são mistos; 14.42 não é suportado — não atualize.", .ru:"DNS/ссылка взяты из открытых источников и не проверены вручную. DNS направляет трафик консоли через чужой сервер, и в сети есть поддельные копии — используй только официальный источник BreadJS. Отчёты смешанные; 14.42 не поддерживается — не обновляйся.", .uk:"DNS/посилання взяті з відкритих джерел і не перевірені вручну. DNS направляє трафік консолі через чужий сервер, і в мережі є підробки — використовуй лише офіційне джерело BreadJS. Відгуки змішані; 14.42 не підтримується — не оновлюйся."],
  "nav.host": [.en:"Host", .es:"Host", .pt:"Host", .ru:"Хост", .uk:"Хост"],
  "hacked": [.en:"HACKED", .es:"HACKEADA", .pt:"HACKEADO", .ru:"ВЗЛОМАНА", .uk:"ЗЛАМАНО"],
  "mode.dns": [.en:"DNS mode · no Mac", .es:"Modo DNS · sin Mac", .pt:"Modo DNS · sem Mac", .ru:"Режим DNS · без Mac", .uk:"Режим DNS · без Mac"],
  "beacon.on": [.en:"ONLINE", .es:"EN RED", .pt:"ONLINE", .ru:"В СЕТИ", .uk:"В МЕРЕЖІ"],
  "beacon.off": [.en:"OFFLINE", .es:"SIN RED", .pt:"OFFLINE", .ru:"НЕ В СЕТИ", .uk:"НЕ В МЕРЕЖІ"],
  "beacon.unknown": [.en:"CHECK", .es:"COMPROBAR", .pt:"VERIFICAR", .ru:"ПРОВЕРЬТЕ", .uk:"ПЕРЕВІРТЕ"],
  "auto.help": [.en:"Auto-check status every 4s", .es:"Comprobar estado cada 4 s", .pt:"Verificar estado a cada 4 s", .ru:"Автопроверка статуса каждые 4 с", .uk:"Автоперевірка статусу кожні 4 с"],
  "auto.label": [.en:"Auto-check", .es:"Auto", .pt:"Auto", .ru:"Автопроверка", .uk:"Автоперевірка"],
  "tag.done": [.en:"done", .es:"listo", .pt:"pronto", .ru:"готово", .uk:"готово"],
  "tag.now": [.en:"now", .es:"ahora", .pt:"agora", .ru:"сейчас", .uk:"зараз"],
  "tag.new": [.en:"NEW", .es:"NUEVO", .pt:"NOVO", .ru:"НОВОЕ", .uk:"НОВЕ"],
  "tag.custom": [.en:"custom", .es:"propio", .pt:"próprio", .ru:"свой", .uk:"свій"],
  "connect.title": [.en:"Connect your console", .es:"Conecta tu consola", .pt:"Conecte o seu console", .ru:"Подключение консоли", .uk:"Підключення консолі"],
  "connect.sub": [.en:"Everything happens right in the steps. No need to go anywhere.", .es:"Todo se hace en los propios pasos. No hay que ir a ningún sitio.", .pt:"Tudo acontece nos próprios passos. Não precisa ir a lugar nenhum.", .ru:"Все действия — прямо в шагах. Никуда уходить не нужно.", .uk:"Усі дії — просто в кроках. Нікуди йти не потрібно."],
  "step.host.title": [.en:"Start the host on your PC", .es:"Inicia el host en tu PC", .pt:"Inicie o host no seu PC", .ru:"Запустить хост на ПК", .uk:"Запустити хост на ПК"],
  "step.host.sub.run": [.en:"host.py is running — PC {ip}", .es:"host.py en marcha — PC {ip}", .pt:"host.py em execução — PC {ip}", .ru:"host.py работает — ПК {ip}", .uk:"host.py працює — ПК {ip}"],
  "step.host.sub.idle": [.en:"serves the Kraken page and a spoof DNS", .es:"sirve la página de Kraken y un DNS falso", .pt:"serve a página do Kraken e um DNS falso", .ru:"поднимет страницу Kraken и подменный DNS", .uk:"підніме сторінку Kraken і підмінний DNS"],
  "btn.host.stop": [.en:"■ Stop host.py", .es:"■ Detener host.py", .pt:"■ Parar host.py", .ru:"■ Остановить host.py", .uk:"■ Зупинити host.py"],
  "btn.host.start": [.en:"▶ Start host.py", .es:"▶ Iniciar host.py", .pt:"▶ Iniciar host.py", .ru:"▶ Запустить host.py", .uk:"▶ Запустити host.py"],
  "step.ps5.title": [.en:"Connect the PS5", .es:"Conecta la PS5", .pt:"Conecte o PS5", .ru:"Подключить PS5", .uk:"Підключити PS5"],
  "step.ps5.sub.on": [.en:"console is online", .es:"la consola está en red", .pt:"o console está online", .ru:"консоль в сети", .uk:"консоль у мережі"],
  "step.ps5.sub.idle": [.en:"enter the console IP and check the link", .es:"introduce la IP de la consola y comprueba la conexión", .pt:"informe o IP do console e verifique a conexão", .ru:"укажите IP приставки и проверьте связь", .uk:"вкажіть IP консолі та перевірте зв'язок"],
  "btn.check": [.en:"Check", .es:"Comprobar", .pt:"Verificar", .ru:"Проверить", .uk:"Перевірити"],
  "step.exploit.title": [.en:"Launch the exploit on PS5", .es:"Ejecuta el exploit en la PS5", .pt:"Execute o exploit no PS5", .ru:"Запустить эксплойт на PS5", .uk:"Запустити експлойт на PS5"],
  "step.exploit.sub.on": [.en:"elfldr is listening on port 9021 — you can load ELF", .es:"elfldr escucha en el puerto 9021 — puedes cargar ELF", .pt:"elfldr escutando na porta 9021 — pode carregar ELF", .ru:"elfldr слушает порт 9021 — можно грузить ELF", .uk:"elfldr слухає порт 9021 — можна вантажити ELF"],
  "step.exploit.sub.idle": [.en:"port 9021 will open — then you can load ELF", .es:"se abrirá el puerto 9021 — luego podrás cargar ELF", .pt:"a porta 9021 abrirá — então poderá carregar ELF", .ru:"откроется порт 9021 — тогда можно грузить ELF", .uk:"відкриється порт 9021 — тоді можна вантажити ELF"],
  "btn.refresh.status": [.en:"↻ Refresh status", .es:"↻ Actualizar estado", .pt:"↻ Atualizar estado", .ru:"↻ Обновить статус", .uk:"↻ Оновити статус"],
  "dns.heading": [.en:"Host is up — now on the console:", .es:"Host activo — ahora en la consola:", .pt:"Host ativo — agora no console:", .ru:"Хост поднят — теперь на консоли:", .uk:"Хост піднято — тепер на консолі:"],
  "dns.s1": [.en:"Settings → Network → Set Up Internet → your network → Advanced → DNS Settings → Manual, set Primary DNS to:", .es:"Ajustes → Red → Configurar internet → tu red → Avanzado → DNS → Manual, pon el DNS primario en:", .pt:"Configurações → Rede → Configurar internet → sua rede → Avançado → DNS → Manual, defina o DNS primário como:", .ru:"Настройки → Сеть → Настроить соединение → ваша сеть → Дополнительно → Настройки DNS → Вручную, Основной DNS:", .uk:"Налаштування → Мережа → Налаштувати з'єднання → ваша мережа → Додатково → Налаштування DNS → Вручну, Основний DNS:"],
  "dns.s2": [.en:"Secondary DNS can be left as 0.0.0.0 or 8.8.8.8. Save and test the connection.", .es:"El DNS secundario puede quedar en 0.0.0.0 u 8.8.8.8. Guarda y prueba la conexión.", .pt:"O DNS secundário pode ficar 0.0.0.0 ou 8.8.8.8. Salve e teste a conexão.", .ru:"Вторичный DNS можно оставить 0.0.0.0 или 8.8.8.8. Сохраните и проверьте соединение.", .uk:"Вторинний DNS можна лишити 0.0.0.0 або 8.8.8.8. Збережіть і перевірте з'єднання."],
  "dns.s3": [.en:"Open Settings → User’s Guide (or the browser) and wait for the Kraken page to load and run.", .es:"Abre Ajustes → Guía del usuario (o el navegador) y espera a que cargue y se ejecute la página de Kraken.", .pt:"Abra Configurações → Guia do usuário (ou o navegador) e aguarde a página do Kraken carregar e rodar.", .ru:"Откройте Настройки → Руководство пользователя (или браузер) и дождитесь загрузки и запуска страницы Kraken.", .uk:"Відкрийте Налаштування → Посібник користувача (або браузер) і дочекайтеся завантаження та запуску сторінки Kraken."],
  "dns.s4": [.en:"On the Inkjet page press Jailbreak and keep User’s Guide open. A first-try failure is normal — reopen the Guide and press Jailbreak again, sometimes several times.", .es:"En la página Inkjet pulsa Jailbreak y mantén abierta la Guía. Fallar al primer intento es normal — reabre la Guía y pulsa Jailbreak de nuevo, a veces varias veces.", .pt:"Na página Inkjet toque em Jailbreak e mantenha o Guia aberto. Falhar na primeira tentativa é normal — reabra o Guia e toque em Jailbreak de novo, às vezes várias vezes.", .ru:"На странице Inkjet нажмите Jailbreak и не закрывайте Руководство. Неудача с первого раза — это норма: переоткройте Руководство и нажмите Jailbreak снова, иногда несколько раз.", .uk:"На сторінці Inkjet натисніть Jailbreak і не закривайте Посібник. Невдача з першого разу — це норма: перевідкрийте Посібник і натисніть Jailbreak знову, іноді кілька разів."],
  "dns.s5": [.en:"After the jailbreak succeeds press Load HEN — AniketosHEN starts and port 9021 opens. Then come back here to load payloads.", .es:"Cuando el jailbreak tenga éxito pulsa Load HEN — AniketosHEN arranca y se abre el puerto 9021. Luego vuelve aquí para cargar payloads.", .pt:"Quando o jailbreak der certo toque em Load HEN — o AniketosHEN inicia e a porta 9021 abre. Depois volte aqui para carregar payloads.", .ru:"После успешного джейлбрейка нажмите Load HEN — запустится AniketosHEN и откроется порт 9021. Потом вернитесь сюда грузить пейлоады.", .uk:"Після успішного джейлбрейку натисніть Load HEN — запуститься AniketosHEN і відкриється порт 9021. Потім поверніться сюди вантажити пейлоади."],
  "dns.retry": [.en:"Sometimes 2–3 tries are needed — that’s normal. The app will light up “HACKED” once port 9021 opens.", .es:"A veces hacen falta 2–3 intentos — es normal. La app mostrará «HACKEADA» cuando se abra el puerto 9021.", .pt:"Às vezes são necessárias 2–3 tentativas — é normal. O app mostrará “HACKEADO” quando a porta 9021 abrir.", .ru:"Иногда нужно 2–3 попытки — это нормально. Приложение зажжёт «ВЗЛОМАНА», как только откроется порт 9021.", .uk:"Інколи потрібно 2–3 спроби — це нормально. Застосунок засвітить «ЗЛАМАНО», щойно відкриється порт 9021."],
  "btn.copy.ip": [.en:"Copy IP", .es:"Copiar IP", .pt:"Copiar IP", .ru:"Копировать IP", .uk:"Копіювати IP"],
  "copied": [.en:"Copied ✓", .es:"Copiado ✓", .pt:"Copiado ✓", .ru:"Скопировано ✓", .uk:"Скопійовано ✓"],
  "celebration.title": [.en:"Console hacked!", .es:"¡Consola hackeada!", .pt:"Console hackeado!", .ru:"Консоль взломана!", .uk:"Консоль зламано!"],
  "celebration.sub": [.en:"Pick the payloads and load them.", .es:"Elige los payloads y cárgalos.", .pt:"Escolha os payloads e carregue-os.", .ru:"Выберите пейлоады и загрузите.", .uk:"Виберіть пейлоади та завантажте."],
  "btn.to.elf": [.en:"Go to ELF", .es:"Ir a ELF", .pt:"Ir para ELF", .ru:"К загрузке ELF", .uk:"До завантаження ELF"],
  "elf.title": [.en:"What to load on the console", .es:"Qué cargar en la consola", .pt:"O que carregar no console", .ru:"Что загрузить на консоль", .uk:"Що завантажити на консоль"],
  "elf.sub": [.en:"Tick one or several. Left-side order is the send order.", .es:"Marca uno o varios. El orden de la izquierda es el orden de envío.", .pt:"Marque um ou vários. A ordem à esquerda é a ordem de envio.", .ru:"Отметьте один или несколько. Порядок слева — порядок отправки.", .uk:"Позначте один або кілька. Порядок ліворуч — порядок надсилання."],
  "elf.sync": [.en:"Payloads from the jail folder and your sources · pick a version per file, newest by default", .es:"Payloads de la carpeta del jail y tus fuentes · elige versión por archivo, la última por defecto", .pt:"Payloads da pasta do jail e das suas fontes · escolha a versão por arquivo, a mais recente por padrão", .ru:"Пейлоады из папки джейла и твоих источников · версию выбираешь на каждый файл, по умолчанию последняя", .uk:"Пейлоади з папки джейлу та твоїх джерел · версію обираєш на кожен файл, за замовчуванням остання"],
  "elf.past": [.en:"Show ELF from previous releases", .es:"Mostrar ELF de versiones anteriores", .pt:"Mostrar ELF de versões anteriores", .ru:"Показать ELF прошлых релизов", .uk:"Показати ELF минулих релізів"],
  "origin.jail": [.en:"jail folder", .es:"carpeta del jail", .pt:"pasta do jail", .ru:"папка джейла", .uk:"папка джейлу"],
  "origin.custom": [.en:"own", .es:"propio", .pt:"próprio", .ru:"свой", .uk:"свій"],
  "ver.reading": [.en:"reading git history…", .es:"leyendo el historial de git…", .pt:"lendo o histórico do git…", .ru:"читаю историю git…", .uk:"читаю історію git…"],
  "ver.single": [.en:"only one version in history", .es:"solo una versión en el historial", .pt:"apenas uma versão no histórico", .ru:"в истории только одна версия", .uk:"в історії лише одна версія"],
  "setup.title": [.en:"Download required files", .es:"Descargar archivos necesarios", .pt:"Baixar arquivos necessários", .ru:"Скачать нужные файлы", .uk:"Завантажити потрібні файли"],
  "setup.need": [.en:"PS5 Trident needs the PS5-Kraken-Jailbreak repository (host.py, HEN and kstuff payloads). Download it now?", .es:"PS5 Trident necesita el repositorio PS5-Kraken-Jailbreak (host.py, HEN y payloads kstuff). ¿Descargar ahora?", .pt:"O PS5 Trident precisa do repositório PS5-Kraken-Jailbreak (host.py, HEN e payloads kstuff). Baixar agora?", .ru:"PS5 Trident нужен репозиторий PS5-Kraken-Jailbreak (host.py, HEN и пейлоады kstuff). Скачать сейчас?", .uk:"PS5 Trident потребує репозиторій PS5-Kraken-Jailbreak (host.py, HEN та пейлоади kstuff). Завантажити зараз?"],
  "setup.download": [.en:"Download", .es:"Descargar", .pt:"Baixar", .ru:"Скачать", .uk:"Завантажити"],
  "setup.cancel": [.en:"Cancel", .es:"Cancelar", .pt:"Cancelar", .ru:"Отмена", .uk:"Скасувати"],
  "setup.working": [.en:"Downloading repository…", .es:"Descargando repositorio…", .pt:"Baixando repositório…", .ru:"Скачиваю репозиторий…", .uk:"Завантажую репозиторій…"],
  "setup.done": [.en:"Ready. Files downloaded.", .es:"Listo. Archivos descargados.", .pt:"Pronto. Arquivos baixados.", .ru:"Готово. Файлы скачаны.", .uk:"Готово. Файли завантажено."],
  "setup.norepo": [.en:"This jailbreak has no files to download — it works via DNS and the console browser.", .es:"Este jailbreak no descarga archivos: funciona mediante DNS y el navegador de la consola.", .pt:"Este jailbreak não baixa arquivos: funciona via DNS e o navegador do console.", .ru:"Этому джейлу нечего скачивать — он работает через DNS и браузер консоли.", .uk:"Цьому джейлу нічого завантажувати — він працює через DNS і браузер консолі."],
  "setup.occupied": [.en:"Folder {dir} already exists and is not a repository. Remove it in Finder and try again.", .es:"La carpeta {dir} ya existe y no es un repositorio. Elimínala en Finder e inténtalo de nuevo.", .pt:"A pasta {dir} já existe e não é um repositório. Remova-a no Finder e tente novamente.", .ru:"Папка {dir} уже есть и это не репозиторий. Удалите её в Finder и попробуйте снова.", .uk:"Папка {dir} вже є і це не репозиторій. Видаліть її у Finder і спробуйте знову."],
  "setup.clt.title": [.en:"Install developer tools", .es:"Instalar herramientas de desarrollador", .pt:"Instalar ferramentas de desenvolvedor", .ru:"Установите инструменты разработчика", .uk:"Встановіть інструменти розробника"],
  "setup.clt.msg": [.en:"PS5 Trident needs git and python3 (Command Line Tools). Click Install, finish the macOS dialog, then reopen PS5 Trident.", .es:"PS5 Trident necesita git y python3 (Command Line Tools). Pulse Instalar, complete el diálogo de macOS y vuelva a abrir PS5 Trident.", .pt:"O PS5 Trident precisa de git e python3 (Command Line Tools). Clique em Instalar, conclua o diálogo do macOS e reabra o PS5 Trident.", .ru:"PS5 Trident нужны git и python3 (Command Line Tools). Нажмите «Установить», завершите установку в окне macOS и откройте PS5 Trident заново.", .uk:"PS5 Trident потребує git і python3 (Command Line Tools). Натисніть «Встановити», завершіть встановлення у вікні macOS і відкрийте PS5 Trident знову."],
  "setup.clt.install": [.en:"Install", .es:"Instalar", .pt:"Instalar", .ru:"Установить", .uk:"Встановити"],
  "setup.clt.after": [.en:"Finish the macOS installer, then reopen PS5 Trident.", .es:"Complete el instalador de macOS y reabra PS5 Trident.", .pt:"Conclua o instalador do macOS e reabra o PS5 Trident.", .ru:"Завершите установку в окне macOS и откройте PS5 Trident заново.", .uk:"Завершіть встановлення в macOS і відкрийте PS5 Trident знову."],
  "upd.title": [.en:"Update available", .es:"Actualización disponible", .pt:"Atualização disponível", .ru:"Доступно обновление", .uk:"Доступне оновлення"],
  "upd.msg": [.en:"A newer version of Kraken ({v}, {n} new commits) is on GitHub. Download it now? Your current version will be backed up.", .es:"Hay una versión nueva de Kraken en GitHub ({v}, {n} commits nuevos). ¿Descargar ahora? Se guardará una copia de la actual.", .pt:"Há uma nova versão do Kraken no GitHub ({v}, {n} commits novos). Baixar agora? A versão atual será salva em backup.", .ru:"На GitHub есть новая версия Kraken ({v}, новых коммитов: {n}). Скачать сейчас? Текущая версия сохранится в бэкап.", .uk:"На GitHub є нова версія Kraken ({v}, нових комітів: {n}). Завантажити зараз? Поточна версія збережеться в бекап."],
  "upd.download": [.en:"Download", .es:"Descargar", .pt:"Baixar", .ru:"Скачать", .uk:"Завантажити"],
  "upd.later": [.en:"Later", .es:"Más tarde", .pt:"Depois", .ru:"Позже", .uk:"Пізніше"],
  "app.badge": [.en:"Update!", .es:"¡Actualizar!", .pt:"Atualizar!", .ru:"Обновить!", .uk:"Оновити!"],
  "app.badge.help": [.en:"A new version of PS5 Trident is available", .es:"Hay una nueva versión de PS5 Trident", .pt:"Há uma nova versão do PS5 Trident", .ru:"Доступна новая версия PS5 Trident", .uk:"Доступна нова версія PS5 Trident"],
  "app.upd.title": [.en:"PS5 Trident {v} available", .es:"PS5 Trident {v} disponible", .pt:"PS5 Trident {v} disponível", .ru:"Доступен PS5 Trident {v}", .uk:"Доступний PS5 Trident {v}"],
  "app.upd.msg": [.en:"A new version of the app is on GitHub.", .es:"Hay una nueva versión de la app en GitHub.", .pt:"Há uma nova versão do app no GitHub.", .ru:"На GitHub есть новая версия приложения.", .uk:"На GitHub є нова версія застосунку."],
  "app.upd.changes": [.en:"What changed:", .es:"Cambios:", .pt:"Mudanças:", .ru:"Что изменилось:", .uk:"Що змінилося:"],
  "app.upd.open": [.en:"Open download", .es:"Abrir descarga", .pt:"Abrir download", .ru:"Открыть загрузку", .uk:"Відкрити завантаження"],
  "app.upd.after": [.en:"The download opens in your browser. Quit the app, then replace it with the new version.", .es:"La descarga se abre en el navegador. Cierre la app y reemplácela por la nueva versión.", .pt:"O download abre no navegador. Feche o app e substitua pela nova versão.", .ru:"Загрузка откроется в браузере. Закройте приложение и замените его новой версией.", .uk:"Завантаження відкриється у браузері. Закрийте застосунок і замініть його новою версією."],
  "app.repo.title": [.en:"App self-update", .es:"Autoactualización de la app", .pt:"Autoatualização do app", .ru:"Самообновление приложения", .uk:"Самооновлення застосунку"],
  "app.repo.hint": [.en:"GitHub repo of PS5 Trident (owner/repo). Leave empty to disable the check.", .es:"Repositorio GitHub de PS5 Trident (owner/repo). Déjelo vacío para desactivar la comprobación.", .pt:"Repositório GitHub do PS5 Trident (owner/repo). Deixe vazio para desativar a verificação.", .ru:"GitHub-репозиторий PS5 Trident (owner/repo). Пусто — проверка отключена.", .uk:"GitHub-репозиторій PS5 Trident (owner/repo). Порожньо — перевірку вимкнено."],
  "app.repo.check": [.en:"Check now", .es:"Comprobar", .pt:"Verificar", .ru:"Проверить", .uk:"Перевірити"],
  "app.repo.note": [.en:"Checked on startup, separately from repository updates. Changelog is built from commits.", .es:"Se comprueba al iniciar, aparte de las actualizaciones de repositorios. El changelog se arma desde los commits.", .pt:"Verificado ao iniciar, separado das atualizações de repositórios. O changelog vem dos commits.", .ru:"Проверяется при запуске, отдельно от обновления репозиториев. Список изменений — из коммитов.", .uk:"Перевіряється під час запуску, окремо від оновлення репозиторіїв. Список змін — з комітів."],
  "app.github": [.en:"Open on GitHub", .es:"Abrir en GitHub", .pt:"Abrir no GitHub", .ru:"Открыть на GitHub", .uk:"Відкрити на GitHub"],
  "src.title": [.en:"ELF sources", .es:"Fuentes de ELF", .pt:"Fontes de ELF", .ru:"Источники ELF", .uk:"Джерела ELF"],
  "src.sub": [.en:"Add any git repository with prebuilt .elf files. They appear in the Load ELF list with a firmware tag.", .es:"Añade cualquier repositorio git con archivos .elf ya compilados. Aparecen en la lista Cargar ELF con una etiqueta de firmware.", .pt:"Adicione qualquer repositório git com arquivos .elf prontos. Eles aparecem na lista Carregar ELF com uma etiqueta de firmware.", .ru:"Добавьте любой git-репозиторий с готовыми .elf. Они появятся в списке «Загрузка ELF» с меткой прошивки.", .uk:"Додайте будь-який git-репозиторій з готовими .elf. Вони з’являться у списку «Завантаження ELF» з міткою прошивки."],
  "src.warn": [.en:"Third-party .elf is unverified code sent straight to the PS5 kernel — a bad payload can crash or damage the console. Add only sources you trust. Repositories with source code (that need “make”) have no ready .elf.", .es:"Un .elf de terceros es código no verificado que va directo al núcleo de la PS5: un payload defectuoso puede bloquear o dañar la consola. Añade solo fuentes de confianza. Los repositorios con código fuente (que necesitan «make») no tienen .elf listos.", .pt:"Um .elf de terceiros é código não verificado enviado direto ao kernel do PS5 — um payload ruim pode travar ou danificar o console. Adicione apenas fontes confiáveis. Repositórios com código-fonte (que precisam de “make”) não têm .elf prontos.", .ru:"Чужой .elf — непроверенный код, уходящий прямо в ядро PS5: кривой пейлоад может повесить или повредить консоль. Добавляйте только проверенные источники. В репозиториях с исходниками (которые надо собирать «make») готовых .elf нет.", .uk:"Чужий .elf — неперевірений код, що йде прямо в ядро PS5: кривий пейлоад може повісити або пошкодити консоль. Додавайте лише перевірені джерела. У репозиторіях з вихідним кодом (які треба збирати «make») готових .elf немає."],
  "src.add.title": [.en:"Add a repository", .es:"Añadir un repositorio", .pt:"Adicionar um repositório", .ru:"Добавить репозиторий", .uk:"Додати репозиторій"],
  "src.fw": [.en:"Firmware:", .es:"Firmware:", .pt:"Firmware:", .ru:"Прошивка:", .uk:"Прошивка:"],
  "src.add": [.en:"Add & download", .es:"Añadir y descargar", .pt:"Adicionar e baixar", .ru:"Добавить и скачать", .uk:"Додати та завантажити"],
  "src.empty": [.en:"No sources yet. Paste a git URL above to add one.", .es:"Aún no hay fuentes. Pega una URL de git arriba para añadir una.", .pt:"Ainda não há fontes. Cole uma URL git acima para adicionar.", .ru:"Источников пока нет. Вставьте git-URL выше, чтобы добавить.", .uk:"Джерел поки немає. Вставте git-URL вище, щоб додати."],
  "src.list": [.en:"Sources: {n}", .es:"Fuentes: {n}", .pt:"Fontes: {n}", .ru:"Источников: {n}", .uk:"Джерел: {n}"],
  "src.update.all": [.en:"Update all", .es:"Actualizar todo", .pt:"Atualizar tudo", .ru:"Обновить все", .uk:"Оновити всі"],
  "src.refresh.help": [.en:"Download / update this source", .es:"Descargar / actualizar esta fuente", .pt:"Baixar / atualizar esta fonte", .ru:"Скачать / обновить источник", .uk:"Завантажити / оновити джерело"],
  "src.remove.help": [.en:"Remove source and its files", .es:"Eliminar la fuente y sus archivos", .pt:"Remover a fonte e seus arquivos", .ru:"Удалить источник и его файлы", .uk:"Видалити джерело та його файли"],
  "src.builtin": [.en:"preinstalled", .es:"preinstalada", .pt:"pré-instalada", .ru:"предуст.", .uk:"попередньо"],
  "src.note": [.en:"ELF from sources are listed on the Load ELF tab, tagged with firmware and the source name.", .es:"Los ELF de las fuentes se listan en la pestaña Cargar ELF, etiquetados con el firmware y el nombre de la fuente.", .pt:"Os ELF das fontes aparecem na aba Carregar ELF, com etiqueta de firmware e nome da fonte.", .ru:"ELF из источников показываются на вкладке «Загрузка ELF» с меткой прошивки и именем источника.", .uk:"ELF з джерел показуються на вкладці «Завантаження ELF» з міткою прошивки та іменем джерела."],
  "elf.empty.title": [.en:"No payloads found", .es:"No se encontraron payloads", .pt:"Nenhum payload encontrado", .ru:"Пейлоады не найдены", .uk:"Пейлоади не знайдено"],
  "elf.empty.sub": [.en:"Download the jailbreak files in “⚙️ Settings”, or add your own .elf below.", .es:"Descarga los archivos del jailbreak en «⚙️ Ajustes», o añade tu propio .elf abajo.", .pt:"Baixe os arquivos do jailbreak em “⚙️ Ajustes”, ou adicione seu próprio .elf abaixo.", .ru:"Скачайте файлы джейла в «⚙️ Настройках» или добавьте свой .elf кнопкой ниже.", .uk:"Завантажте файли джейла в «⚙️ Налаштуваннях» або додайте свій .elf кнопкою нижче."],
  "elf.add": [.en:"Add your own .elf…", .es:"Añadir tu .elf…", .pt:"Adicionar seu .elf…", .ru:"Добавить свой .elf…", .uk:"Додати свій .elf…"],
  "elf.warn": [.en:"⚠️ Port 9021 is closed — finish the connection first (🎮).", .es:"⚠️ El puerto 9021 está cerrado — termina la conexión primero (🎮).", .pt:"⚠️ A porta 9021 está fechada — conclua a conexão primeiro (🎮).", .ru:"⚠️ Порт 9021 закрыт — сначала завершите подключение (🎮).", .uk:"⚠️ Порт 9021 закритий — спершу завершіть підключення (🎮)."],
  "elf.none": [.en:"Nothing ticked", .es:"Nada marcado", .pt:"Nada marcado", .ru:"Ничего не отмечено", .uk:"Нічого не позначено"],
  "elf.count": [.en:"Ticked {n} · will be sent in order", .es:"Marcados {n} · se enviarán en orden", .pt:"Marcados {n} · serão enviados em ordem", .ru:"Отмечено {n} · отправятся по порядку", .uk:"Позначено {n} · надішлються по черзі"],
  "elf.pause": [.en:"pause", .es:"pausa", .pt:"pausa", .ru:"пауза", .uk:"пауза"],
  "elf.sec": [.en:"s", .es:"s", .pt:"s", .ru:"с", .uk:"с"],
  "btn.load.selected": [.en:"Load ticked", .es:"Cargar marcados", .pt:"Carregar marcados", .ru:"Загрузить отмеченные", .uk:"Завантажити позначені"],
  "elf.order.note": [.en:"Order matters for the HEN → loader chain: it follows the order in which you tick.", .es:"El orden importa para la cadena HEN → cargador: sigue el orden en que marcas.", .pt:"A ordem importa para a cadeia HEN → carregador: segue a ordem em que você marca.", .ru:"Порядок важен для цепочки HEN → загрузчик: он задаётся порядком, в котором вы ставите галочки.", .uk:"Порядок важливий для ланцюжка HEN → завантажувач: він задається порядком, у якому ви ставите позначки."],
  "ver.title": [.en:"Saved versions", .es:"Versiones guardadas", .pt:"Versões salvas", .ru:"Сохранённые версии", .uk:"Збережені версії"],
  "ver.sub": [.en:"Roll back to a version you saved earlier, or remove old copies.", .es:"Vuelve a una versión guardada antes, o elimina copias viejas.", .pt:"Volte a uma versão salva antes, ou remova cópias antigas.", .ru:"Откат на ранее сохранённую версию или удаление старых копий.", .uk:"Відкат на раніше збережену версію або видалення старих копій."],
  "ver.pick": [.en:"Version", .es:"Versión", .pt:"Versão", .ru:"Версия", .uk:"Версія"],
  "ver.checking": [.en:"Checking available versions…", .es:"Comprobando versiones disponibles…", .pt:"Verificando versões disponíveis…", .ru:"Проверяю доступные версии…", .uk:"Перевіряю доступні версії…"],
  "ver.none": [.en:"No versions available", .es:"No hay versiones disponibles", .pt:"Nenhuma versão disponível", .ru:"Версий пока нет", .uk:"Версій поки немає"],
  "ver.newer": [.en:"A newer version is available: {v}", .es:"Hay una versión más nueva: {v}", .pt:"Há uma versão mais nova: {v}", .ru:"Доступна более свежая версия: {v}", .uk:"Доступна свіжіша версія: {v}"],
  "ver.update": [.en:"Update", .es:"Actualizar", .pt:"Atualizar", .ru:"Обновить", .uk:"Оновити"],
  "ver.loading": [.en:"Downloading version {v}…", .es:"Descargando la versión {v}…", .pt:"Baixando a versão {v}…", .ru:"Скачиваю версию {v}…", .uk:"Завантажую версію {v}…"],
  "ver.loaded": [.en:"Version {v} is ready.", .es:"La versión {v} está lista.", .pt:"A versão {v} está pronta.", .ru:"Версия {v} готова.", .uk:"Версія {v} готова."],
  "ver.failed": [.en:"Could not switch to version {v}.", .es:"No se pudo cambiar a la versión {v}.", .pt:"Não foi possível mudar para a versão {v}.", .ru:"Не удалось переключиться на версию {v}.", .uk:"Не вдалося перейти на версію {v}."],
  "ver.norepo": [.en:"Jailbreak files are not downloaded yet.", .es:"Los archivos del jailbreak aún no están descargados.", .pt:"Os arquivos do jailbreak ainda não foram baixados.", .ru:"Файлы джейла ещё не скачаны.", .uk:"Файли джейла ще не завантажені."],
  "ver.current": [.en:"Current", .es:"Actual", .pt:"Atual", .ru:"Текущая", .uk:"Поточна"],
  "ver.latest": [.en:"Latest", .es:"Última", .pt:"Última", .ru:"Последняя", .uk:"Остання"],
  "btn.check.github": [.en:"Check on GitHub", .es:"Comprobar en GitHub", .pt:"Verificar no GitHub", .ru:"Проверить на GitHub", .uk:"Перевірити на GitHub"],
  "ver.rollback": [.en:"Roll back to a previous version", .es:"Volver a una versión anterior", .pt:"Voltar a uma versão anterior", .ru:"Откатиться на прошлую версию", .uk:"Відкотитися на попередню версію"],
  "ver.nobackups": [.en:"No backups yet — they appear after “Update repositories” (⚙️ Host).", .es:"Aún no hay copias — aparecen tras «Actualizar repositorios» (⚙️ Host).", .pt:"Ainda sem backups — aparecem após “Atualizar repositórios” (⚙️ Host).", .ru:"Бэкапов пока нет — появятся после «Обновить репозитории» (⚙️ Хост).", .uk:"Бекапів поки немає — з'являться після «Оновити репозиторії» (⚙️ Хост)."],
  "btn.open": [.en:"Open", .es:"Abrir", .pt:"Abrir", .ru:"Открыть", .uk:"Відкрити"],
  "btn.load.version": [.en:"Load ELF of version", .es:"Cargar ELF de la versión", .pt:"Carregar ELF da versão", .ru:"Загрузить ELF версии", .uk:"Завантажити ELF версії"],
  "ver.note": [.en:"Sends the payloads from the chosen saved version — the current setup stays untouched.", .es:"Envía los payloads de la versión guardada elegida — la configuración actual no se toca.", .pt:"Envia os payloads da versão salva escolhida — a configuração atual não é alterada.", .ru:"Отправит пейлоады из выбранной сохранённой версии — текущая установка не затрагивается.", .uk:"Надішле пейлоади з обраної збереженої версії — поточне встановлення не зачіпається."],
  "bk.del.help": [.en:"Delete this backup", .es:"Eliminar esta copia", .pt:"Excluir este backup", .ru:"Удалить этот бэкап", .uk:"Видалити цей бекап"],
  "bk.del.title": [.en:"Delete backup?", .es:"¿Eliminar copia?", .pt:"Excluir backup?", .ru:"Удалить бэкап?", .uk:"Видалити бекап?"],
  "bk.del.msg": [.en:"“{name}” will be permanently removed from disk.", .es:"«{name}» se eliminará del disco de forma permanente.", .pt:"“{name}” será removido do disco permanentemente.", .ru:"«{name}» будет безвозвратно удалён с диска.", .uk:"«{name}» буде безповоротно видалено з диска."],
  "bk.del.ok": [.en:"Delete", .es:"Eliminar", .pt:"Excluir", .ru:"Удалить", .uk:"Видалити"],
  "bk.del.done": [.en:"Backup deleted.", .es:"Copia eliminada.", .pt:"Backup excluído.", .ru:"Бэкап удалён.", .uk:"Бекап видалено."],
  "bk.delall": [.en:"Delete all", .es:"Eliminar todo", .pt:"Excluir tudo", .ru:"Удалить все", .uk:"Видалити всі"],
  "bk.delall.title": [.en:"Delete all backups?", .es:"¿Eliminar todas las copias?", .pt:"Excluir todos os backups?", .ru:"Удалить все бэкапы?", .uk:"Видалити всі бекапи?"],
  "bk.delall.msg": [.en:"All {n} backups will be permanently removed from disk.", .es:"Las {n} copias se eliminarán del disco de forma permanente.", .pt:"Todos os {n} backups serão removidos do disco permanentemente.", .ru:"Все бэкапы ({n}) будут безвозвратно удалены с диска.", .uk:"Усі бекапи ({n}) буде безповоротно видалено з диска."],
  "bk.delall.ok": [.en:"Delete all", .es:"Eliminar todo", .pt:"Excluir tudo", .ru:"Удалить все", .uk:"Видалити всі"],
  "btn.refresh.list": [.en:"↻ Refresh list", .es:"↻ Actualizar lista", .pt:"↻ Atualizar lista", .ru:"↻ Обновить список", .uk:"↻ Оновити список"],
  "host.title": [.en:"Host and updates", .es:"Host y actualizaciones", .pt:"Host e atualizações", .ru:"Хост и обновления", .uk:"Хост і оновлення"],
  "host.sub": [.en:"Starting host.py is here too, and right in the wizard.", .es:"Iniciar host.py está aquí también, y en el propio asistente.", .pt:"Iniciar host.py está aqui também, e no próprio assistente.", .ru:"Запуск host.py есть и тут, и прямо в мастере.", .uk:"Запуск host.py є і тут, і просто в майстрі."],
  "auto.jb": [.en:"Auto-Jailbreak", .es:"Auto-Jailbreak", .pt:"Auto-Jailbreak", .ru:"Auto-Jailbreak", .uk:"Auto-Jailbreak"],
  "auto.hen": [.en:"Auto-HEN on success", .es:"Auto-HEN al tener éxito", .pt:"Auto-HEN no sucesso", .ru:"Auto-HEN при успехе", .uk:"Auto-HEN при успіху"],
  "host.sudo": [.en:"The sudo password is entered in the Terminal window. The --ps5 flag is added when a PS5 IP is set.", .es:"La contraseña sudo se introduce en la ventana de Terminal. El flag --ps5 se añade si hay una IP de PS5.", .pt:"A senha do sudo é digitada na janela do Terminal. A flag --ps5 é adicionada se houver um IP do PS5.", .ru:"sudo-пароль вводится в окне Terminal. Флаг --ps5 добавляется, если указан IP PS5.", .uk:"sudo-пароль вводиться у вікні Terminal. Прапорець --ps5 додається, якщо вказано IP PS5."],
  "btn.update.repos": [.en:"Update jailbreak files (with backup)", .es:"Actualizar archivos del jailbreak (con copia)", .pt:"Atualizar arquivos do jailbreak (com backup)", .ru:"Обновить файлы джейла (с бэкапом)", .uk:"Оновити файли джейла (з резервом)"],
  "host.backupnote": [.en:"Old versions are stored in backups/<date> before updating.", .es:"Las versiones antiguas se guardan en backups/<fecha> antes de actualizar.", .pt:"As versões antigas vão para backups/<data> antes de atualizar.", .ru:"Старые версии складываются в backups/<дата> перед обновлением.", .uk:"Старі версії складаються в backups/<дата> перед оновленням."],
  "jb.dev": [.en:"DEV", .es:"DEV", .pt:"DEV", .ru:"DEV", .uk:"DEV"],
  "jb.source.help": [.en:"Open {name} developers' page", .es:"Abrir la página de los desarrolladores de {name}", .pt:"Abrir a página dos desenvolvedores do {name}", .ru:"Открыть страницу разработчиков {name}", .uk:"Відкрити сторінку розробників {name}"],
  "btn.connect": [.en:"Connect", .es:"Conectar", .pt:"Conectar", .ru:"Соединение", .uk:"З'єднання"],
  "btn.disconnect": [.en:"Disconnect", .es:"Desconectar", .pt:"Desconectar", .ru:"Отключить", .uk:"Відключити"],
  "btn.disconnect.help": [.en:"Clear this console and connect another", .es:"Borra esta consola y conecta otra", .pt:"Limpa este console e conecta outro", .ru:"Сбросить эту консоль и подключить другую", .uk:"Скинути цю консоль і підключити іншу"],
  "elf.conn.ready": [.en:"Connected · elfldr open on 9021", .es:"Conectado · elfldr abierto en 9021", .pt:"Conectado · elfldr aberto na 9021", .ru:"Соединение есть · elfldr открыт на 9021", .uk:"З'єднання є · elfldr відкритий на 9021"],
  "elf.conn.off": [.en:"No answer. Check the IP and that the exploit stage is running on the console.", .es:"Sin respuesta. Verifica la IP y que la etapa del exploit esté activa en la consola.", .pt:"Sem resposta. Verifique o IP e se a etapa do exploit está ativa no console.", .ru:"Нет ответа. Проверь IP и что на консоли запущена стадия эксплойта.", .uk:"Немає відповіді. Перевір IP і що на консолі запущена стадія експлойта."],
  "host.datadir": [.en:"Data folder", .es:"Carpeta de datos", .pt:"Pasta de dados", .ru:"Папка с файлами", .uk:"Папка з файлами"],
  "host.datadir.note": [.en:"The app stores downloaded files and backups here automatically.", .es:"La app guarda aquí los archivos descargados y las copias, automáticamente.", .pt:"O app guarda aqui os arquivos baixados e os backups, automaticamente.", .ru:"Сюда программа сама складывает скачанные файлы и бэкапы.", .uk:"Сюди програма сама складає завантажені файли та резервні копії."],
  "log.title": [.en:"📜 Log", .es:"📜 Registro", .pt:"📜 Registro", .ru:"📜 Лог", .uk:"📜 Журнал"],
  "btn.clear": [.en:"Clear", .es:"Limpiar", .pt:"Limpar", .ru:"Очистить", .uk:"Очистити"],
  "log.empty": [.en:"— events will appear here —", .es:"— los eventos aparecerán aquí —", .pt:"— os eventos aparecerão aqui —", .ru:"— события появятся здесь —", .uk:"— події з'являться тут —"],
]

// MARK: - Тема «Abyssal console»

// Тёмная «морская» тема (Deep): глубокий navy-фон, один синий акцент.
enum T {
    static let canvas  = Color(red: 0.059, green: 0.102, blue: 0.169)  // #0F1A2B область контента (navy)
    static let abyss   = Color(red: 0.039, green: 0.075, blue: 0.125)  // #0A1320 фон окна / боковая панель
    static let abyss2  = Color(red: 0.082, green: 0.133, blue: 0.227)  // #15223A поля ввода
    static let panel   = Color(red: 0.090, green: 0.145, blue: 0.239)  // #17253D карточки / шапка
    static let panelHi = Color(red: 0.125, green: 0.200, blue: 0.329)  // #203354 наведение / метки
    static let kraken  = Color(red: 0.145, green: 0.388, blue: 0.922)  // #2563EB акцент / CTA (синий, насыщенный)
    static let teal    = Color(red: 0.176, green: 0.831, blue: 0.655)  // #2DD4A7 успех / в сети
    static let amber   = Color(red: 0.961, green: 0.651, blue: 0.137)  // #F5A623 внимание
    static let ink     = Color(red: 0.918, green: 0.945, blue: 0.984)  // #EAF1FB текст
    static let ink2    = Color(red: 0.639, green: 0.706, blue: 0.808)  // #A3B4CE вторичный
    static let slate   = Color(red: 0.392, green: 0.463, blue: 0.573)  // #647692 третичный / idle
    static let hair    = Color.white.opacity(0.10)
}

extension Font {
    static func mono(_ s: CGFloat, _ w: Font.Weight = .regular) -> Font { .system(size: s, weight: w, design: .monospaced) }
    static func rnd(_ s: CGFloat, _ w: Font.Weight = .regular) -> Font { .system(size: s, weight: w, design: .rounded) }
    static func fa(_ s: CGFloat) -> Font { .custom("FontAwesome6Free-Solid", size: s) }   // Font Awesome 6 Free Solid
    static func fab(_ s: CGFloat) -> Font { .custom("FontAwesome6Brands-Regular", size: s) }  // Font Awesome 6 Brands
}

// Глифы Font Awesome 6 Free (Solid), Unicode из Private Use Area.
enum FA {
    static let gamepad = "\u{f11b}"
    static let upload  = "\u{f093}"
    static let globe   = "\u{f0ac}"
    static let puzzle  = "\u{f12e}"
    static let gear    = "\u{f013}"
    static let rotate  = "\u{f021}"
    static let trash   = "\u{f1f8}"
    static let circleX = "\u{f057}"
    static let check   = "\u{f00c}"
    static let copy    = "\u{f0c5}"
    static let unlock  = "\u{f09c}"
    static let bolt    = "\u{f0e7}"
    static let shield  = "\u{f3ed}"
    static let play    = "\u{f04b}"
    static let stop    = "\u{f04d}"
    static let download = "\u{f019}"
    static let folderOpen = "\u{f07c}"
    static let history = "\u{f1da}"
    static let tag     = "\u{f02b}"
    static let plus    = "\u{f067}"
}

// Иконка Font Awesome как замена Image(systemName:).
struct FAIcon: View {
    let glyph: String; var size: CGFloat = 13
    var body: some View { Text(glyph).font(.fa(size)) }
}

// Иконка-логотип из набора Font Awesome Brands (GitHub и т.п.).
enum FAB { static let github = "\u{f09b}" }
struct FABIcon: View {
    let glyph: String; var size: CGFloat = 13
    var body: some View { Text(glyph).font(.fab(size)) }
}

// Регистрирует встроенный в бандл шрифт Font Awesome при запуске.
func registerBundledFonts() {
    for name in ["FontAwesome6Free-Solid", "FontAwesome6Brands-Regular"] {
        if let url = Bundle.main.url(forResource: name, withExtension: "otf") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }
}

struct KrakenButton: ButtonStyle {
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.rnd(13, .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 15).padding(.vertical, 8)
            .background(T.kraken.opacity(c.isPressed ? 0.78 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .opacity(c.isPressed ? 0.9 : 1)
    }
}
struct GhostButton: ButtonStyle {
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.rnd(13, .medium)).foregroundStyle(T.ink)
            .padding(.horizontal, 13).padding(.vertical, 7)
            .background(T.panelHi.opacity(c.isPressed ? 0.55 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(T.hair, lineWidth: 1))
    }
}

extension View {
    func field(_ width: CGFloat? = nil) -> some View {
        self.textFieldStyle(.plain).font(.mono(12)).foregroundStyle(T.ink)
            .padding(.horizontal, 8).padding(.vertical, 6).frame(width: width)
            .background(T.abyss2).clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(T.hair, lineWidth: 1))
    }
    func panel() -> some View {
        self.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(T.panel).clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(T.hair, lineWidth: 1))
    }
}

// MARK: - Переиспользуемые вьюхи

// Статус-маяк: пульсирующая точка глубоководного свечения
struct Beacon: View {
    let online: Bool?       // nil = неизвестно
    var lang: Lang = .ru
    var tint: Color { switch online { case .some(true): return T.teal; case .some(false): return T.slate; default: return T.ink2 } }
    var label: String { switch online { case .some(true): return loc("beacon.on", lang); case .some(false): return loc("beacon.off", lang); default: return loc("beacon.unknown", lang) } }
    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                if online == true {
                    TimelineView(.animation) { tl in
                        let p = abs(sin(tl.date.timeIntervalSinceReferenceDate * 1.8))
                        Circle().stroke(tint.opacity(0.5), lineWidth: 2)
                            .frame(width: 10, height: 10).scaleEffect(1 + p * 1.4).opacity(1 - p)
                    }
                }
                Circle().fill(tint).frame(width: 9, height: 9)
                    .shadow(color: tint.opacity(online == true ? 0.9 : 0), radius: 5)
            }
            Text(label).font(.rnd(12, .bold)).foregroundStyle(tint).tracking(0.5)
        }
        .padding(.horizontal, 11).padding(.vertical, 6)
        .background((online == true ? T.teal : T.ink2).opacity(0.10))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(tint.opacity(0.35), lineWidth: 1))
    }
}

struct NavItem: View {
    let icon: String; let label: String; let selected: Bool; let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Text(icon).font(.fa(14)).foregroundStyle(selected ? .white : T.ink2).frame(width: 22)
                Text(label).font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? .white : T.ink)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8).padding(.horizontal, 10)
            .background(selected ? T.kraken : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// Шаг мастера: done → тил, active → янтарь-пульс, idle → сланец
struct Milestone: View {
    let emoji: String; let title: String; let subtitle: String; let done: Bool; let active: Bool
    var ring: Color { done ? T.teal : (active ? T.amber : T.slate) }
    var body: some View {
        HStack(spacing: 13) {
            ZStack {
                if active && !done {
                    TimelineView(.animation) { tl in
                        let s = 1.0 + 0.10 * abs(sin(tl.date.timeIntervalSinceReferenceDate * 2.2))
                        Circle().fill(T.amber.opacity(0.14)).frame(width: 48, height: 48).scaleEffect(s)
                    }
                } else {
                    Circle().fill(ring.opacity(done ? 0.16 : 0.08)).frame(width: 48, height: 48)
                }
                Circle().stroke(ring.opacity(done || active ? 0.55 : 0.25), lineWidth: 1.5).frame(width: 48, height: 48)
                Text(done ? "✅" : emoji).font(.system(size: 23))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.rnd(14.5, .semibold)).foregroundStyle(done || active ? T.ink : T.ink2)
                Text(subtitle).font(.system(size: 12)).foregroundStyle(T.ink2)
            }
            Spacer(minLength: 6)
            if done { Text("готово").font(.rnd(11, .bold)).foregroundStyle(T.teal) }
            else if active { Text("ждём…").font(.rnd(11, .medium)).foregroundStyle(T.amber) }
        }
        .padding(12).panel()
    }
}

// Небольшая цветная плашка-метка
struct Tag: View {
    let text: String; var fg: Color = T.teal; var bg: Color = T.panelHi
    var body: some View {
        Text(text).font(.rnd(10, .bold)).foregroundStyle(fg)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(bg).clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// Вертикальный разделитель с перетаскиванием по горизонтали (ширина боковой панели)
struct VHandle: View {
    let onDrag: (CGFloat, Bool) -> Void
    var body: some View {
        Color.clear.frame(width: 7)
            .overlay(Rectangle().fill(T.hair).frame(width: 1))
            .contentShape(Rectangle())
            .onHover { $0 ? NSCursor.resizeLeftRight.set() : NSCursor.arrow.set() }
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { onDrag($0.translation.width, false) }
                .onEnded { onDrag($0.translation.width, true) })
    }
}

// Горизонтальный разделитель с перетаскиванием по вертикали (высота лога)
struct HHandle: View {
    let onDrag: (CGFloat, Bool) -> Void
    var body: some View {
        Color.clear.frame(height: 8)
            .overlay(
                VStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 1).fill(T.slate.opacity(0.6)).frame(width: 34, height: 2)
                }
            )
            .background(T.hair)
            .contentShape(Rectangle())
            .onHover { $0 ? NSCursor.resizeUpDown.set() : NSCursor.arrow.set() }
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { onDrag($0.translation.height, false) }
                .onEnded { onDrag($0.translation.height, true) })
    }
}

struct DashButton: ButtonStyle {
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.rnd(12.5, .semibold)).foregroundStyle(c.isPressed ? T.ink : T.ink2)
            .frame(maxWidth: .infinity).padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 12)
                .stroke(T.slate.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, dash: [5])))
    }
}

// Шаг процесса с номером: done → зелёная галочка, active → акцентный кружок (+ мягкая пульсация), idle → серый.
struct StepCard<A: View>: View {
    let number: Int; let title: String; let subtitle: String
    let done: Bool; let active: Bool; var pulse: Bool = true; let lang: Lang
    let actions: A
    init(number: Int, title: String, subtitle: String, done: Bool, active: Bool, pulse: Bool = true, lang: Lang, @ViewBuilder actions: () -> A) {
        self.number = number; self.title = title; self.subtitle = subtitle
        self.done = done; self.active = active; self.pulse = pulse; self.lang = lang; self.actions = actions()
    }
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                if active && !done && pulse {
                    TimelineView(.animation) { tl in
                        let s = 1.0 + 0.14 * abs(sin(tl.date.timeIntervalSinceReferenceDate * 2.0))
                        Circle().fill(T.kraken.opacity(0.16)).frame(width: 30, height: 30).scaleEffect(s)
                    }
                }
                Circle().fill(done ? T.teal : (active ? T.kraken : T.panelHi)).frame(width: 28, height: 28)
                if done { FAIcon(glyph: FA.check, size: 12).foregroundStyle(.white) }
                else { Text("\(number)").font(.system(size: 13, weight: .semibold)).foregroundStyle(active ? .white : T.slate) }
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(done || active ? T.ink : T.ink2)
                    if done { Tag(text: loc("tag.done", lang), fg: T.teal, bg: T.teal.opacity(0.14)) }
                    else if active { Tag(text: loc("tag.now", lang), fg: T.kraken, bg: T.kraken.opacity(0.12)) }
                }
                Text(subtitle).font(.system(size: 12.5)).foregroundStyle(T.ink2).fixedSize(horizontal: false, vertical: true)
                actions
            }
            Spacer(minLength: 0)
        }
        .padding(15).frame(maxWidth: .infinity, alignment: .leading)
        .background(T.panel).clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(active && !done ? T.kraken.opacity(0.3) : T.hair, lineWidth: 1))
    }
}

// Строка выбора ELF (галочка + порядок + метки)
struct PayloadRow: View {
    let group: PayloadGroup
    let order: Int?
    let selected: Bool
    let expanded: Bool
    let loading: Bool
    let versions: [PayloadVersion]
    let chosenSha: String
    let chosenLabel: String
    let latestLabel: String
    var lang: Lang = .ru
    let toggle: () -> Void
    let expand: () -> Void
    let choose: (String) -> Void
    let remove: () -> Void

    var sizeStr: String { group.headSize > 0 ? String(format: "%.1f МБ", Double(group.headSize) / 1_048_576) : "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Button(action: toggle) {
                    ZStack {
                        // прозрачная заливка + contentShape → кликается вся площадь, а не только контур
                        RoundedRectangle(cornerRadius: 6).fill(selected ? T.teal : Color.black.opacity(0.001)).frame(width: 19, height: 19)
                        RoundedRectangle(cornerRadius: 6).stroke(selected ? T.teal : T.slate, lineWidth: 2).frame(width: 19, height: 19)
                        if selected {
                            Text("✓").font(.system(size: 11, weight: .black)).foregroundStyle(.white)
                        }
                    }
                    .padding(5)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                Text(order.map(String.init) ?? "").font(.mono(12, .bold)).foregroundStyle(T.teal).frame(width: 15)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(group.file).font(.mono(12.5, .medium)).foregroundStyle(T.ink).lineLimit(1).truncationMode(.middle)
                        Tag(text: group.fw)
                        if group.isNew { Tag(text: loc("tag.new", lang), fg: .white, bg: T.kraken) }
                        if group.custom { Tag(text: loc("tag.custom", lang), fg: T.amber, bg: T.amber.opacity(0.14)) }
                    }
                    if !sizeStr.isEmpty { Text(sizeStr).font(.system(size: 11)).foregroundStyle(T.slate) }
                }
                Spacer(minLength: 4)
                // Выбор версии (прячем для своих файлов — у них истории нет)
                if !group.custom {
                    Button(action: expand) {
                        HStack(spacing: 5) {
                            Text(chosenLabel).font(.mono(11, .medium)).foregroundStyle(chosenSha.isEmpty ? T.ink2 : T.teal)
                            Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(T.slate)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(T.panelHi).clipShape(Capsule())
                    }.buttonStyle(.plain)
                }
                if group.custom {
                    Button(action: remove) { FAIcon(glyph: FA.circleX, size: 14) }
                        .buttonStyle(.plain).foregroundStyle(T.slate)
                }
            }
            if expanded && !group.custom {
                Rectangle().fill(T.hair).frame(height: 1).padding(.top, 10)
                if loading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(loc("ver.reading", lang)).font(.system(size: 11)).foregroundStyle(T.ink2)
                    }.padding(.top, 9)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(versions) { v in versionRow(v) }
                    }.padding(.top, 8)
                    if versions.count <= 1 {
                        Text(loc("ver.single", lang)).font(.system(size: 10.5)).foregroundStyle(T.slate).padding(.top, 4)
                    }
                }
            }
        }
        .padding(12)
        .background(selected ? T.teal.opacity(0.07) : T.panel)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? T.teal.opacity(0.55) : T.hair, lineWidth: 1))
    }

    private func versionRow(_ v: PayloadVersion) -> some View {
        let isSel = (v.sha == chosenSha)
        let label = v.isHead ? (v.date.isEmpty ? latestLabel : "\(latestLabel) · \(v.date)")
                             : "\(v.date) · \(String(v.sha.prefix(7)))"
        return Button { choose(v.sha) } label: {
            HStack(spacing: 8) {
                Image(systemName: isSel ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 12)).foregroundStyle(isSel ? T.teal : T.slate)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(label).font(.mono(11, isSel ? .semibold : .regular)).foregroundStyle(isSel ? T.ink : T.ink2)
                        if v.isHead { Tag(text: latestLabel, fg: T.teal, bg: T.teal.opacity(0.14)) }
                    }
                    if !v.subject.isEmpty {
                        Text(v.subject).font(.system(size: 10.5)).foregroundStyle(T.slate).lineLimit(1).truncationMode(.tail)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4).padding(.horizontal, 6)
            .background(isSel ? T.teal.opacity(0.08) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

// MARK: - Главная

struct ContentView: View {
    @ObservedObject var m: AppModel
    private let tabKeys = [(FA.unlock, "nav.jail"), (FA.upload, "nav.elf"), (FA.globe, "nav.sources"), (FA.history, "nav.versions"), (FA.gear, "nav.settings")]

    var body: some View {
        ZStack {
            T.abyss.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                Rectangle().fill(T.hair).frame(height: 1)
                HStack(spacing: 0) {
                    sidebar
                    VHandle { m.dragSidebar($0, ended: $1) }
                    ScrollView {
                        content
                            .padding(24)
                            .frame(maxWidth: 680, alignment: .leading)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .background(T.canvas)
                }
                logPane
            }
        }
        .frame(minWidth: 720, idealWidth: 840, maxWidth: .infinity,
               minHeight: 580, idealHeight: 720, maxHeight: .infinity)
        .tint(T.kraken)
        .preferredColorScheme(.dark)
        .onAppear { m.startup() }
    }

    // MARK: Шапка — бренд + статус
    var header: some View {
        HStack(spacing: 11) {
            Text("🔱").font(.system(size: 19))
            Text("PS5 Trident").font(.system(size: 16.5, weight: .semibold)).foregroundStyle(T.ink).tracking(0.2)
            if m.appUpdateAvailable {
                Button { m.showAppUpdateDialog() } label: {
                    HStack(spacing: 4) { FAIcon(glyph: FA.rotate, size: 9); Text(m.tr("app.badge")) }
                        .font(.system(size: 10.5, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(T.kraken))
                }.buttonStyle(.plain).help(m.tr("app.badge.help"))
            }
            Spacer()
            // Статус-подключение и мониторинг нужны только Kraken (Mac раздаёт host.py и шлёт ELF).
            // Для ElNino Mac не участвует — показываем нейтральную метку режима вместо пинга PS5.
            if m.jailbreak.method == .elf {
                if m.port9021 {
                    HStack(spacing: 5) {
                        Circle().fill(T.teal).frame(width: 6, height: 6)
                        Text(m.tr("hacked")).font(.system(size: 11, weight: .bold)).foregroundStyle(T.teal).tracking(0.4)
                    }
                }
                Beacon(online: m.ps5Online, lang: m.lang)
            } else {
                Tag(text: m.tr("mode.dns"), fg: T.ink2, bg: T.panelHi)
            }
            Menu {
                ForEach(Lang.allCases) { lg in Button { m.lang = lg } label: { Text("\(lg.flag)  \(lg.title)") } }
            } label: {
                Text("\(m.lang.flag) \(m.lang.rawValue.uppercased())").font(.system(size: 11, weight: .semibold)).foregroundStyle(T.ink2)
            }.menuStyle(.borderlessButton).fixedSize()
            if m.jailbreak.method == .elf {
                Text(m.tr("auto.label")).font(.system(size: 11)).foregroundStyle(T.ink2).help(m.tr("auto.help"))
                Toggle("", isOn: Binding(get: { m.autoMonitor }, set: { m.autoMonitor = $0; m.setMonitor($0) }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden().help(m.tr("auto.help"))
                Button { m.refreshStatus() } label: {
                    if m.checking { ProgressView().controlSize(.small) } else { FAIcon(glyph: FA.rotate) }
                }.buttonStyle(GhostButton())
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(T.panel)
    }

    var sidebar: some View {
        VStack(spacing: 3) {
            ForEach(Array(tabKeys.enumerated()), id: \.offset) { i, t in
                NavItem(icon: t.0, label: m.tr(t.1), selected: m.tab == i) { m.tab = i }
            }
            Spacer()
        }
        .frame(width: m.sidebarWidth).padding(.horizontal, 8).padding(.vertical, 12).background(T.abyss)
    }

    @ViewBuilder var content: some View {
        switch m.tab {
        case 1: elfTab
        case 2: sourcesTab
        case 3: versionsTab
        case 4: settingsTab
        default: jailTab
        }
    }

    // Общие помощники
    func pageTitle(_ t: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(t).font(.system(size: 19, weight: .bold)).foregroundStyle(T.ink)
            Text(sub).font(.system(size: 12.5)).foregroundStyle(T.ink2).fixedSize(horizontal: false, vertical: true)
        }
    }
    func sectionHeader(_ t: String) -> some View {
        Text(t).font(.system(size: 15.5, weight: .semibold)).foregroundStyle(T.ink)
    }
    func warnBox(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            FAIcon(glyph: FA.shield, size: 13).foregroundStyle(T.amber)
            Text(text).font(.system(size: 11.5)).foregroundStyle(T.amber).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(T.amber.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(T.amber.opacity(0.25), lineWidth: 1))
    }
    func copyChip(label: String, value: String, key: String) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 12)).foregroundStyle(T.ink2).frame(width: 40, alignment: .leading)
            Text(value).font(.mono(12.5)).foregroundStyle(T.ink).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            Button { m.copyValue(value, key: key) } label: {
                HStack(spacing: 5) { FAIcon(glyph: m.copiedKey == key ? FA.check : FA.copy); Text(m.copiedKey == key ? m.tr("copied") : m.tr("jb.copy")) }
            }.buttonStyle(GhostButton())
        }
    }

    // MARK: Вкладка «Джейл» — выбор + пошаговый гид
    var jailTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            pageTitle(m.tr("jail.pick"), m.tr("jail.pick.sub"))
            jailPicker
            if m.jailPicked {
                if m.jailbreak.method == .elf && !m.jailbreak.repo.isEmpty { versionBar }
                if m.jailbreak.method == .elf { krakenSteps } else { elninoSteps }
            }
        }
        .animation(.spring(response: 0.4), value: m.jailPicked)
        .animation(.spring(response: 0.4), value: m.jailbreakID)
        .animation(.spring(response: 0.4), value: m.port9021)
        .animation(.spring(response: 0.4), value: m.ps5Online)
        .animation(.spring(response: 0.4), value: m.hostRunning)
    }

    // Имя аккаунта разработчиков из ссылки github.com/<аккаунт>/...
    func ghAccount(_ url: String) -> String {
        guard let r = url.range(of: "github.com/") else { return url }
        let tail = url[r.upperBound...]
        return String(tail.split(separator: "/").first ?? Substring(tail))
    }

    var jailPicker: some View {
        HStack(spacing: 12) {
            ForEach(BUILTIN_JAILBREAKS) { jb in
                let active = m.jailPicked && m.jailbreakID == jb.id
                Button { m.jailbreakID = jb.id; m.jailPicked = true } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 7) {
                            FAIcon(glyph: jb.method == .elf ? FA.upload : FA.globe, size: 12).foregroundStyle(active ? T.kraken : T.slate)
                            Text(jb.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(T.ink)
                            Spacer()
                            if active { FAIcon(glyph: FA.check, size: 12).foregroundStyle(T.kraken) }
                        }
                        Text("FW " + jb.fw).font(.system(size: 12)).foregroundStyle(T.ink2)
                        Tag(text: m.tr(jb.method == .elf ? "jb.tag.elf" : "jb.tag.dns"), fg: T.ink2, bg: T.panelHi)
                        HStack(spacing: 0) {
                            Spacer()
                            Button { m.openURLString(jb.source) } label: {
                                HStack(spacing: 6) {
                                    FABIcon(glyph: FAB.github, size: 12).foregroundStyle(T.ink2)
                                    Text(ghAccount(jb.source)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(T.ink2)
                                    Text(m.tr("jb.dev")).font(.system(size: 8.5, weight: .bold)).foregroundStyle(T.slate).tracking(0.5)
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Capsule().fill(T.panelHi))
                                }
                            }.buttonStyle(.plain)
                            .help(m.tr("jb.source.help").replacingOccurrences(of: "{name}", with: jb.name))
                        }
                    }
                    .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    .background(active ? T.kraken.opacity(0.06) : T.panel)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(active ? T.kraken.opacity(0.7) : T.hair, lineWidth: active ? 1.5 : 1))
                }.buttonStyle(.plain)
            }
        }
    }

    // Выбор версии эксплойта: список подтягивается при старте, выбранная скачивается по клику
    var versionBar: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                FAIcon(glyph: FA.tag, size: 12).foregroundStyle(T.ink2)
                Text(m.tr("ver.pick")).font(.system(size: 12.5, weight: .medium)).foregroundStyle(T.ink2)
                if m.jbVersions.isEmpty {
                    Text(m.versionsBusy ? m.tr("ver.checking") : m.tr("ver.none"))
                        .font(.system(size: 12)).foregroundStyle(T.slate)
                } else {
                    Picker("", selection: Binding(
                        get: { m.selectedVersion.isEmpty ? (m.jbVersions.first ?? "") : m.selectedVersion },
                        set: { m.loadVersion($0) }
                    )) {
                        ForEach(m.jbVersions, id: \.self) { v in
                            Text(v == m.jbVersions.first ? "\(v) · \(m.tr("ver.latest"))" : v).tag(v)
                        }
                    }.labelsHidden().frame(maxWidth: 240).disabled(m.busy)
                }
                if m.versionsBusy || m.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button { m.refreshVersions() } label: { FAIcon(glyph: FA.rotate, size: 12) }
                    .buttonStyle(GhostButton()).disabled(m.versionsBusy).help(m.tr("ver.checking"))
            }
            if let nv = m.newerVersion {
                HStack(spacing: 9) {
                    FAIcon(glyph: FA.bolt, size: 11).foregroundStyle(T.amber)
                    Text(m.tr("ver.newer").replacingOccurrences(of: "{v}", with: nv))
                        .font(.system(size: 11.5)).foregroundStyle(T.amber)
                    Button { m.loadVersion(nv) } label: { Text(m.tr("ver.update")) }
                        .buttonStyle(KrakenButton()).disabled(m.busy)
                }
            }
        }
        .padding(12).background(T.panel).clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(T.hair, lineWidth: 1))
    }

    // Kraken: IP → host.py → эксплойт → пейлоады
    var krakenSteps: some View {
        VStack(alignment: .leading, spacing: 12) {
            StepCard(number: 1, title: m.tr("step.ps5.title"),
                     subtitle: m.ps5Online == true ? m.tr("step.ps5.sub.on") : m.tr("step.ps5.sub.idle"),
                     done: m.ps5Online == true, active: m.ps5Online != true, lang: m.lang) {
                HStack(spacing: 8) {
                    TextField("192.168.x.x", text: $m.ps5IP).field(130)
                    Text(":").foregroundStyle(T.ink2)
                    TextField("9021", text: $m.port).field(54)
                    Button { m.refreshStatus() } label: {
                        if m.checking { ProgressView().controlSize(.small) } else { Text(m.tr("btn.check")) }
                    }.buttonStyle(GhostButton())
                }
            }
            StepCard(number: 2, title: m.tr("step.host.title"),
                     subtitle: m.hostRunning ? m.tr("step.host.sub.run").replacingOccurrences(of: "{ip}", with: m.pcIP) : m.tr("step.host.sub.idle"),
                     done: m.hostRunning, active: !m.hostRunning && m.ps5Online == true, lang: m.lang) {
                HStack(spacing: 9) {
                    if m.hostRunning {
                        Button { m.stopHost() } label: { Text(m.tr("btn.host.stop")) }.buttonStyle(GhostButton())
                    } else {
                        Button { m.startHost() } label: { Text(m.tr("btn.host.start")) }.buttonStyle(KrakenButton())
                        Toggle("Auto-JB", isOn: $m.autoJailbreak).toggleStyle(.checkbox).font(.system(size: 11)).foregroundStyle(T.ink2)
                        Toggle("Auto-HEN", isOn: $m.autoHEN).toggleStyle(.checkbox).font(.system(size: 11)).foregroundStyle(T.ink2)
                    }
                }
            }
            StepCard(number: 3, title: m.tr("step.exploit.title"),
                     subtitle: m.port9021 ? m.tr("step.exploit.sub.on") : m.tr("step.exploit.sub.idle"),
                     done: m.port9021, active: m.hostRunning && !m.port9021, lang: m.lang) {
                VStack(alignment: .leading, spacing: 9) {
                    if m.hostRunning && !m.port9021 { dnsHint }
                    Button { m.refreshStatus() } label: { Text(m.tr("btn.refresh.status")) }.buttonStyle(GhostButton())
                }
            }
            StepCard(number: 4, title: m.tr("jail.payload.title"),
                     subtitle: m.port9021 ? m.tr("jail.payload.sub") : m.tr("jail.locked"),
                     done: false, active: m.port9021, lang: m.lang) {
                if m.port9021 { payloadList }
            }
        }
    }

    var payloadList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Circle().fill(T.teal).frame(width: 7, height: 7)
                Text(m.tr("elf.sync")).font(.system(size: 11)).foregroundStyle(T.ink2)
                Spacer()
                Button { pickCustomElf() } label: {
                    HStack(spacing: 6) { FAIcon(glyph: FA.plus, size: 11); Text(m.tr("elf.add")) }
                }.buttonStyle(GhostButton())
            }
            if !m.elfGroups.isEmpty { payloadActionBar }
            if m.elfGroups.isEmpty {
                VStack(spacing: 10) {
                    FAIcon(glyph: FA.upload, size: 26).foregroundStyle(T.slate)
                    Text(m.tr("elf.empty.title")).font(.system(size: 13, weight: .semibold)).foregroundStyle(T.ink)
                    Text(m.tr("elf.empty.sub")).font(.system(size: 12)).foregroundStyle(T.ink2).multilineTextAlignment(.center)
                    Button { pickCustomElf() } label: {
                        HStack(spacing: 6) { FAIcon(glyph: FA.plus, size: 11); Text(m.tr("elf.add")) }
                    }.buttonStyle(KrakenButton()).padding(.top, 2)
                }.frame(maxWidth: .infinity).padding(.vertical, 20)
            } else {
                ForEach(m.sourceOrder, id: \.self) { origin in
                    let items = m.groupsOf(origin)
                    let open = !m.collapsedSources.contains(origin)
                    let sel = m.selectedCountIn(origin)
                    VStack(alignment: .leading, spacing: 8) {
                        Button { withAnimation(.spring(response: 0.3)) { m.toggleSource(origin) } } label: {
                            HStack(spacing: 8) {
                                Image(systemName: open ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10, weight: .bold)).foregroundStyle(T.slate).frame(width: 12)
                                FAIcon(glyph: FA.folderOpen, size: 11).foregroundStyle(T.kraken)
                                Text(origin).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(T.ink)
                                Tag(text: "\(items.count)", fg: T.ink2, bg: T.panelHi)
                                if sel > 0 { Tag(text: "✓\(sel)", fg: T.teal, bg: T.teal.opacity(0.14)) }
                                Spacer()
                            }
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(T.panelHi.opacity(0.5)).clipShape(RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.plain)
                        if open {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(items) { g in
                                    PayloadRow(group: g, order: m.groupOrder(g.id), selected: m.selectedGroups.contains(g.id),
                                               expanded: m.expandedGroups.contains(g.id), loading: m.loadingVersions.contains(g.id),
                                               versions: m.groupVersions[g.id] ?? [], chosenSha: m.chosenSha(g.id),
                                               chosenLabel: m.chosenLabel(g), latestLabel: m.tr("ver.latest"), lang: m.lang,
                                               toggle: { m.toggleGroup(g.id) }, expand: { m.toggleExpand(g) },
                                               choose: { m.chooseVersion(g.id, $0) }, remove: { m.removeCustomGroup(g) })
                                }
                            }.padding(.leading, 12)
                        }
                    }
                }
            }
            Text(m.tr("elf.order.note")).font(.system(size: 11)).foregroundStyle(T.slate)
        }
        .padding(.top, 4)
    }

    // Панель действий (счётчик выбранного, пауза, «Загрузить выбранное») — сверху, над списком.
    var payloadActionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(m.selectedGroups.isEmpty ? m.tr("elf.none") : m.tr("elf.count").replacingOccurrences(of: "{n}", with: "\(m.selectedGroups.count)"))
                    .font(.system(size: 12)).foregroundStyle(m.selectedGroups.isEmpty ? T.ink2 : T.teal)
                Spacer()
                Text(m.tr("elf.pause")).font(.system(size: 12)).foregroundStyle(T.ink2)
                TextField("3.0", text: $m.delay).field(46)
                Text(m.tr("elf.sec")).font(.system(size: 12)).foregroundStyle(T.ink2)
                Button { m.sendSelected() } label: {
                    HStack(spacing: 6) { FAIcon(glyph: FA.upload, size: 11); Text(m.tr("btn.load.selected")) }
                }.buttonStyle(KrakenButton()).disabled(m.busy || m.selectedGroups.isEmpty)
                if m.busy { ProgressView().controlSize(.small) }
            }
            if !m.port9021 {
                Text(m.tr("elf.warn")).font(.system(size: 11)).foregroundStyle(T.amber)
            }
        }
    }

    func stepLine(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(n)").font(.mono(11, .bold)).foregroundStyle(T.amber)
                .frame(width: 18, height: 18).background(T.amber.opacity(0.14)).clipShape(Circle())
            Text(text).font(.system(size: 12)).foregroundStyle(T.ink2).fixedSize(horizontal: false, vertical: true)
        }
    }

    var dnsHint: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(m.tr("dns.heading")).font(.system(size: 12.5, weight: .bold)).foregroundStyle(T.amber)
            stepLine(1, m.tr("dns.s1"))
            HStack(spacing: 9) {
                Text(m.pcIP).font(.mono(14, .bold)).foregroundStyle(T.ink)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(T.panelHi).clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(T.amber.opacity(0.5), lineWidth: 1))
                    .textSelection(.enabled)
                Button { m.copyPCIP() } label: {
                    HStack(spacing: 5) { FAIcon(glyph: m.ipCopied ? FA.check : FA.copy); Text(m.ipCopied ? m.tr("copied") : m.tr("btn.copy.ip")) }
                }.buttonStyle(GhostButton()).disabled(!m.pcIP.t.contains("."))
            }.padding(.leading, 26)
            stepLine(2, m.tr("dns.s2"))
            stepLine(3, m.tr("dns.s3"))
            stepLine(4, m.tr("dns.s4"))
            stepLine(5, m.tr("dns.s5"))
            Text(m.tr("dns.retry")).font(.system(size: 11)).foregroundStyle(T.slate).padding(.top, 2)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(T.amber.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(T.amber.opacity(0.25), lineWidth: 1))
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    // ElNino: DNS консоли → страница в браузере (Mac не участвует)
    var elninoSteps: some View {
        VStack(alignment: .leading, spacing: 12) {
            warnBox(m.tr("jb.elnino.note"))
            StepCard(number: 1, title: m.tr("elnino.s1.title"), subtitle: m.tr("jb.dns.steps"),
                     done: false, active: true, pulse: false, lang: m.lang) {
                copyChip(label: m.tr("jb.dns.label"), value: m.jailbreak.dns, key: "elnino.dns")
            }
            StepCard(number: 2, title: m.tr("elnino.s2.title"), subtitle: m.tr("elnino.s2.sub"),
                     done: false, active: true, pulse: false, lang: m.lang) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        copyChip(label: m.tr("jb.url.label"), value: m.jailbreak.url, key: "elnino.url")
                        Button { m.openURLString(m.jailbreak.url) } label: { Text(m.tr("jb.open.page")) }.buttonStyle(GhostButton())
                    }
                    elninoRun
                }
            }
        }
    }

    // ElNino: что делать на самой консоли (из официального README BreadJS/elnino)
    var elninoRun: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(m.tr("elnino.run.title")).font(.system(size: 12.5, weight: .bold)).foregroundStyle(T.amber)
            stepLine(1, m.tr("elnino.run.1"))
            stepLine(2, m.tr("elnino.run.2"))
            stepLine(3, m.tr("elnino.run.3"))
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(T.amber.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(T.amber.opacity(0.25), lineWidth: 1))
    }

    // MARK: Вкладка «Загрузка ELF» — ручная отправка пейлоадов
    var elfTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            pageTitle(m.tr("nav.elf"), m.tr("elf.sub"))
            HStack(spacing: 8) {
                Text("PS5").font(.system(size: 12, weight: .medium)).foregroundStyle(T.ink2)
                TextField("192.168.x.x", text: $m.ps5IP).field(130)
                Text(":").foregroundStyle(T.ink2)
                TextField("9021", text: $m.port).field(54)
                Button { m.refreshStatus() } label: {
                    HStack(spacing: 6) {
                        if m.checking { ProgressView().controlSize(.small) } else { FAIcon(glyph: FA.bolt, size: 11) }
                        Text(m.tr("btn.connect"))
                    }
                }.buttonStyle(KrakenButton()).disabled(m.checking || m.ps5IP.t.isEmpty)
                if !m.ps5IP.t.isEmpty {
                    Button { m.disconnect() } label: {
                        HStack(spacing: 6) { FAIcon(glyph: FA.circleX, size: 11); Text(m.tr("btn.disconnect")) }
                    }.buttonStyle(GhostButton()).help(m.tr("btn.disconnect.help"))
                }
                Beacon(online: m.ps5Online, lang: m.lang)
            }
            if m.port9021 {
                HStack(spacing: 6) {
                    FAIcon(glyph: FA.check, size: 11).foregroundStyle(T.teal)
                    Text(m.tr("elf.conn.ready")).font(.system(size: 11.5)).foregroundStyle(T.teal)
                }
            } else if m.ps5Online == false {
                Text(m.tr("elf.conn.off")).font(.system(size: 11.5)).foregroundStyle(T.amber)
            }
            payloadList
        }
        .onAppear { m.refreshElf() }   // подхватываем удалённые/добавленные в Finder файлы
    }

    // MARK: Вкладка «Источники» — репозитории с готовыми ELF
    var sourcesTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            pageTitle(m.tr("src.title"), m.tr("src.sub"))
            sourcesSection
        }
    }

    // MARK: Вкладка «Версии» — текущая/последняя + бэкапы
    var versionsTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            pageTitle(m.tr("ver.title"), m.tr("ver.sub"))
            versionsSection
        }
    }

    var sourcesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            warnBox(m.tr("src.warn"))
            VStack(alignment: .leading, spacing: 8) {
                Text(m.tr("src.add.title")).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(T.ink)
                TextField("https://github.com/user/repo", text: $m.newSourceURL).field(360)
                HStack(spacing: 8) {
                    Text(m.tr("src.fw")).font(.system(size: 12)).foregroundStyle(T.ink2)
                    TextField("14.00", text: $m.newSourceFW).field(90)
                    Button { m.addSource() } label: { Text(m.tr("src.add")) }
                        .buttonStyle(KrakenButton()).disabled(m.busy || m.newSourceURL.t.isEmpty)
                    if m.busy { ProgressView().controlSize(.small) }
                }
            }
            .padding(12).background(T.panel).clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(T.hair, lineWidth: 1))
            if m.sources.isEmpty {
                Text(m.tr("src.empty")).font(.system(size: 12)).foregroundStyle(T.ink2)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
            } else {
                HStack {
                    Text(m.tr("src.list").replacingOccurrences(of: "{n}", with: "\(m.sources.count)"))
                        .font(.system(size: 12)).foregroundStyle(T.ink2)
                    Spacer()
                    Button { m.updateAllSources() } label: { Text(m.tr("src.update.all")) }
                        .buttonStyle(GhostButton()).disabled(m.busy)
                }
                ForEach(m.sources) { s in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 7) {
                                Text(s.name).font(.mono(12.5, .medium)).foregroundStyle(T.ink).lineLimit(1)
                                if !s.fw.isEmpty { Tag(text: s.fw.lowercased().hasPrefix("fw") ? s.fw : "FW \(s.fw)") }
                                if s.builtin == true { Tag(text: m.tr("src.builtin"), fg: T.ink2, bg: T.panelHi) }
                            }
                            Text(s.url).font(.system(size: 10.5)).foregroundStyle(T.slate).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 4)
                        Button { m.cloneSource(s) } label: { FAIcon(glyph: FA.rotate) }
                            .buttonStyle(.plain).foregroundStyle(T.teal).disabled(m.busy).help(m.tr("src.refresh.help"))
                        Button { m.removeSource(s.id) } label: { FAIcon(glyph: FA.trash) }
                            .buttonStyle(.plain).foregroundStyle(T.slate).disabled(m.busy).help(m.tr("src.remove.help"))
                    }
                    .padding(12).background(T.panel).clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(T.hair, lineWidth: 1))
                }
                Text(m.tr("src.note")).font(.system(size: 11)).foregroundStyle(T.slate)
            }
        }
    }

    var versionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(m.tr("ver.rollback")).font(.system(size: 13, weight: .semibold)).foregroundStyle(T.ink)
            if m.backups.isEmpty {
                Text(m.tr("ver.nobackups")).font(.system(size: 12)).foregroundStyle(T.ink2)
            } else {
                HStack(spacing: 10) {
                    Picker("", selection: $m.selectedBackup) {
                        ForEach(m.backups) { b in Text(b.label).tag(b.id) }
                    }.labelsHidden().frame(maxWidth: 280)
                    Button { m.openInFinder(m.selectedBackup) } label: { Text(m.tr("btn.open")) }.buttonStyle(GhostButton())
                    Button { m.sendFolder(URL(fileURLWithPath: m.selectedBackup + "/artifacts/kstuff")) } label: { Text(m.tr("btn.load.version")) }
                        .buttonStyle(KrakenButton()).disabled(m.busy || m.ps5IP.t.isEmpty)
                    Button { m.deleteBackup(m.selectedBackup) } label: { FAIcon(glyph: FA.trash, size: 13) }
                        .buttonStyle(GhostButton()).help(m.tr("bk.del.help")).disabled(m.selectedBackup.isEmpty)
                }
                Text(m.tr("ver.note")).font(.system(size: 11)).foregroundStyle(T.slate)
            }
            HStack(spacing: 10) {
                Button { m.refreshBackups(); m.refreshElf() } label: { Text(m.tr("btn.refresh.list")) }.buttonStyle(GhostButton())
                if !m.backups.isEmpty {
                    Button { m.deleteAllBackups() } label: { Text(m.tr("bk.delall")) }.buttonStyle(GhostButton())
                }
            }
        }
    }

    // MARK: Вкладка «Настройки» — хост, папки, обновление приложения
    var settingsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            pageTitle(m.tr("settings.title"), m.tr("settings.sub"))
            Button { m.updateRepos() } label: {
                HStack(spacing: 6) {
                    if m.busy { ProgressView().controlSize(.small) } else { FAIcon(glyph: FA.download, size: 11) }
                    Text(m.tr("btn.update.repos"))
                }
            }.buttonStyle(GhostButton()).disabled(m.busy)
            Text(m.tr("host.backupnote")).font(.system(size: 11)).foregroundStyle(T.slate)
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(m.tr("host.datadir")).foregroundStyle(T.ink2).frame(width: 110, alignment: .leading)
                    TextField("", text: $m.baseDir).field()
                    Button { m.openInFinder(m.baseDir) } label: { FAIcon(glyph: FA.folderOpen, size: 12) }
                        .buttonStyle(.plain).foregroundStyle(T.ink2).help(m.tr("btn.open"))
                }
                Text(m.tr("host.datadir.note")).font(.system(size: 10.5)).foregroundStyle(T.slate)
            }.font(.system(size: 11)).padding(.top, 4)
            Rectangle().fill(T.hair).frame(height: 1).padding(.vertical, 2)
            Text(m.tr("app.repo.title")).font(.system(size: 13, weight: .semibold)).foregroundStyle(T.ink)
            Text(m.tr("app.repo.hint")).font(.system(size: 11)).foregroundStyle(T.slate)
            HStack(spacing: 9) {
                TextField("owner/repo", text: $m.appRepo).field()
                Button { m.checkAppUpdate() } label: {
                    HStack(spacing: 6) { FAIcon(glyph: FA.rotate, size: 11); Text(m.tr("app.repo.check")) }
                }.buttonStyle(GhostButton()).disabled(m.appRepo.t.isEmpty)
            }.font(.system(size: 11))
            Text(m.tr("app.repo.note")).font(.system(size: 11)).foregroundStyle(T.slate)
            Rectangle().fill(T.hair).frame(height: 1).padding(.vertical, 2)
            HStack(spacing: 8) {
                FAIcon(glyph: FA.shield, size: 12).foregroundStyle(T.ink2)
                Text("PS5 Trident").font(.system(size: 12, weight: .semibold)).foregroundStyle(T.ink)
                Spacer()
                Button { m.openURLString("https://github.com/MotoSquid/PS5-Kraken-Jailbreak") } label: {
                    HStack(spacing: 5) { FAIcon(glyph: FA.globe, size: 11); Text(m.tr("app.github")) }
                }.buttonStyle(GhostButton())
            }
        }
    }

    // MARK: Постоянная панель лога
    var logPane: some View {
        VStack(spacing: 0) {
            HHandle { m.dragLog($0, ended: $1) }
            HStack {
                Text(m.tr("log.title")).font(.system(size: 12, weight: .semibold)).foregroundStyle(T.ink2)
                Spacer()
                Button { m.log = "" } label: { Text(m.tr("btn.clear")) }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(T.slate)
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            ScrollViewReader { proxy in
                ScrollView {
                    Text(m.log.isEmpty ? m.tr("log.empty") : m.log)
                        .font(.mono(11)).foregroundStyle(m.log.isEmpty ? T.slate : T.ink.opacity(0.85))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).id("end")
                        .padding(10)
                }
                .onChange(of: m.log) { _ in proxy.scrollTo("end", anchor: .bottom) }
            }
            .frame(height: m.logHeight).background(T.abyss2)
        }
        .background(T.abyss)
    }

    func pickCustomElf() {
        let p = NSOpenPanel(); p.allowsMultipleSelection = false; p.canChooseDirectories = false; p.canChooseFiles = true
        if p.runModal() == .OK, let url = p.url { m.addCustomElf(url) }
    }
}

@main
struct KrakenHelperApp: App {
    @StateObject var m = AppModel()
    init() { registerBundledFonts() }
    var body: some Scene {
        WindowGroup("PS5 Trident") { ContentView(m: m) }
            .windowResizability(.contentMinSize)
            .defaultSize(width: 740, height: 700)
    }
}
