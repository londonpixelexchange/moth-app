// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit
import CoreFoundation
import Sparkle
import Security

#if MOTH_UPDATER_E2E
/// Compiled only into private signed updater-test hosts. Production builds
/// contain neither this environment override nor a configurable feed endpoint.
enum MothUpdaterE2E {
    private struct Context { let root: URL; let feed: URL }
    private static let context: Context = {
        let environment = ProcessInfo.processInfo.environment
        let path: String, address: String
        if CommandLine.arguments.contains("--updater-e2e") {
            guard let launchRoot = environment["MOTH_UPDATER_E2E_ROOT"],
                  let launchFeed = environment["MOTH_UPDATER_E2E_FEED"] else {
                fatalError("Private updater host requires its isolated test launch configuration")
            }
            path = launchRoot; address = launchFeed
        } else {
            // Sparkle relaunches the replacement bundle without forwarding the
            // original launch arguments or environment. These values are part
            // of the private host's signed Info.plist, never a user default.
            guard let signedRoot = Bundle.main.object(forInfoDictionaryKey:"MothUpdaterE2ERoot") as? String,
                  let signedFeed = Bundle.main.object(forInfoDictionaryKey:"MothUpdaterE2EFeed") as? String else {
                fatalError("Private updater host requires its signed isolated test configuration")
            }
            path = signedRoot; address = signedFeed
        }
        let root = URL(fileURLWithPath:path).standardizedFileURL.resolvingSymlinksInPath()
        let prefix = "moth-updater-e2e-"
        var directory: ObjCBool = false
        guard root.deletingLastPathComponent().path == URL(fileURLWithPath:"/private/tmp").standardizedFileURL.resolvingSymlinksInPath().path,root.lastPathComponent.hasPrefix(prefix),
              root.lastPathComponent.count > prefix.count,
              FileManager.default.fileExists(atPath:root.path,isDirectory:&directory),directory.boolValue,
              let parts = URLComponents(string:address),parts.scheme == "http",parts.host == "127.0.0.1",
              let port = parts.port,(1...65535).contains(port),parts.user == nil,parts.password == nil,
              parts.query == nil,parts.fragment == nil,parts.path == "/appcast.xml",let feed = parts.url else {
            fatalError("Private updater host requires an existing isolated root and loopback feed")
        }
        let token = String(root.lastPathComponent.dropFirst(prefix.count))
        guard Bundle.main.object(forInfoDictionaryKey:"SUDefaultsDomain") as? String == "dev.getmoth.Moth.updater-e2e."+token else {
            fatalError("Private updater host requires an isolated Sparkle preferences domain")
        }
        return Context(root:root,feed:feed)
    }()
    static var root: URL { context.root }
    static var feed: URL { context.feed }
}
#endif

enum MothBuild {
    struct Identity: Decodable { let commit:String; let shortCommit:String; let dirty:Bool }
    static let identity:Identity? = {
        guard let url=Bundle.main.url(forResource:"BuildIdentity",withExtension:"json"),let data=try? Data(contentsOf:url) else { return nil }
        return try? JSONDecoder().decode(Identity.self,from:data)
    }()
    static var identifier:String {
        guard let identity else { return "unknown" }
        return identity.shortCommit+(identity.dirty ? "-dirty":"")
    }
}

/// The public release feed contains version metadata and an HTTPS download link only.
struct MothVersion: Comparable {
    let numbers: [Int]
    let prerelease: [String]
    init?(_ string: String) {
        guard !string.isEmpty,string.count<=128 else { return nil }
        let baseAndMetadata=string.split(separator:"+",maxSplits:1,omittingEmptySubsequences:false)
        let parts=baseAndMetadata[0].split(separator:"-",maxSplits:1,omittingEmptySubsequences:false)
        let values=parts[0].split(separator:".",omittingEmptySubsequences:false)
        let parsed=values.compactMap { Int($0) }
        guard (1...3).contains(values.count),values.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),parsed.count==values.count else { return nil }
        func validIdentifiers(_ value: Substring)->Bool {
            !value.isEmpty && value.split(separator:".",omittingEmptySubsequences:false).allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0=="-") } }
        }
        if baseAndMetadata.count==2,!validIdentifiers(baseAndMetadata[1]) { return nil }
        if parts.count==2 {
            guard validIdentifiers(parts[1]) else { return nil }
            for identifier in parts[1].split(separator:".") where identifier.allSatisfy({ $0.isNumber }) {
                if identifier.count>1,identifier.first=="0" { return nil }
            }
        }
        numbers=parsed+Array(repeating:0,count:3-parsed.count)
        prerelease=parts.count==2 ? parts[1].split(separator:".").map(String.init):[]
    }
    static func <(lhs: Self,rhs: Self)->Bool {
        for (a,b) in zip(lhs.numbers,rhs.numbers) where a != b { return a<b }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        for (a,b) in zip(lhs.prerelease,rhs.prerelease) where a != b {
            let numericA=a.allSatisfy { $0.isNumber },numericB=b.allSatisfy { $0.isNumber }
            if numericA && numericB { return a.count==b.count ? a<b:a.count<b.count }
            if numericA { return true }
            if numericB { return false }
            return a<b
        }
        return lhs.prerelease.count<rhs.prerelease.count
    }
}

struct MothRelease: Equatable {
    let version: String
    let build: Int?
    let download: URL
    let minimumSystemVersion: String?
    var commit:String? = nil
}

enum UpdateOutcome: Equatable {
    case noPublicRelease,upToDate,available(MothRelease),requiresNewerSystem(MothRelease)
}

enum MothUpdateError: LocalizedError {
    case invalidRelease,serviceUnavailable
    var errorDescription: String? {
        switch self {
        case .invalidRelease:return localized("The update service returned an unreadable release. Please try again later.")
        case .serviceUnavailable:return localized("The update service is unavailable. Please try again later.")
        }
    }
}

final class UpdateChecker {
    typealias Loader = (URLRequest,@escaping (Result<Data,Error>)->Void)->Void
    static let endpoint=URL(string:"https://getmoth.dev/api/mac-release")!
    private let loader: Loader
    private let currentVersion: String
    private let currentBuild: Int
    private let systemVersion: OperatingSystemVersion
    var onStateChange: (()->Void)?
    var presenter: ((Result<UpdateOutcome,Error>)->Void)?
    private var legacyChecking=false
    private var installer: MothUpdateInstalling?
    var isChecking: Bool { legacyChecking || (installer.map { !$0.canCheckForUpdates } ?? false) }
    var canInstallInApp: Bool { installer != nil }
    var automaticUpdatesEnabled: Bool {
        get { installer?.automaticUpdatesEnabled ?? false }
        set { installer?.automaticUpdatesEnabled = newValue; onStateChange?() }
    }
    func useInstaller(_ value: MothUpdateInstalling?) {
        installer?.onStateChange = nil; installer = value
        value?.onStateChange = { [weak self,weak value] in guard let self,let value else { return }; self.status = value.status; self.presentPendingInstallPrompt(); self.onStateChange?() }
        onStateChange?()
    }
    func enableInstallation(willRelaunch: @escaping ()->Void = {},cycleFinished: @escaping ()->Void = {}) {
        guard installer == nil,MothBuild.identity?.dirty == false,SparkleUpdateInstaller.isOfficialSignedHost,let value = SparkleUpdateInstaller(willRelaunch:willRelaunch,cycleFinished:cycleFinished) else { return }
        useInstaller(value)
    }
    private(set) var status=""
    private var manualRequested=false
    private var pendingInstallPrompt=false
    private var manualInstallCheckGeneration=0
    private func presentPendingInstallPrompt() {
        guard pendingInstallPrompt,let installer,installer.canCheckForUpdates else { return }
        pendingInstallPrompt=false
        installer.check(manual:true)
    }
    init(version: String=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "0.0.0",build: Int=Int(Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "0") ?? 0,systemVersion: OperatingSystemVersion=ProcessInfo.processInfo.operatingSystemVersion,loader: @escaping Loader=UpdateChecker.load) {
        currentVersion=version;currentBuild=build;self.systemVersion=systemVersion;self.loader=loader
    }
    static func evaluate(_ data: Data,currentVersion: String,currentBuild: Int,systemVersion: OperatingSystemVersion)->UpdateOutcome? {
        guard data.count<=65536,let raw=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any] else { return nil }
        if raw.isEmpty { return .noPublicRelease }
        guard let version=raw["version"] as? String,let latest=MothVersion(version),let current=MothVersion(currentVersion),let address=raw["diskImage"] as? String,let url=URL(string:address),url.scheme=="https",url.host?.lowercased()=="getmoth.dev",url.user==nil,url.password==nil,url.port==nil || url.port==443 else { return nil }
        var build: Int?
        if let value=raw["build"] {
            if let string=value as? String { build=Int(string) }
            else if let number=value as? NSNumber,CFGetTypeID(number) != CFBooleanGetTypeID(),number.doubleValue.rounded()==number.doubleValue,Double(number.int64Value)==number.doubleValue { build=Int(exactly:number.int64Value) }
            guard let parsed=build,parsed>=0 else { return nil }
        }
        let minimum=raw["minimumSystemVersion"] as? String
        if raw["minimumSystemVersion"] != nil,minimum==nil { return nil }
        var commit:String?
        if let value=raw["commit"] {
            guard let hash=value as? String,(7...64).contains(hash.count),hash.allSatisfy({$0.isASCII && $0.isHexDigit}) else { return nil }
            commit=hash.lowercased()
        }
        var release=MothRelease(version:version,build:build,download:url,minimumSystemVersion:minimum)
        release.commit=commit
        guard latest>current || (latest==current && (build ?? currentBuild)>currentBuild) else { return .upToDate }
        if let minimum {
            guard let required=MothVersion(minimum),required.prerelease.isEmpty else { return nil }
            let system=MothVersion("\(systemVersion.majorVersion).\(systemVersion.minorVersion).\(systemVersion.patchVersion)")!
            if system<required { return .requiresNewerSystem(release) }
        }
        return .available(release)
    }
    func check(manual: Bool) {
        if manual,let installer {
            manualInstallCheckGeneration += 1; pendingInstallPrompt=false
            installer.check(manual:true); return
        }
        manualRequested = manualRequested || manual
        guard !legacyChecking else { return }
        // A launch check must announce availability even when Sparkle is set
        // to download scheduled updates silently. Installation still goes
        // through Sparkle's signed feed and archive verification.
        let generation=manualInstallCheckGeneration
        legacyChecking=true;status=localized("Checking for updates…");onStateChange?()
        var request=URLRequest(url:Self.endpoint,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:12)
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.setValue("Moth/"+currentVersion,forHTTPHeaderField:"User-Agent")
        loader(request) { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let outcome=result.flatMap { data -> Result<UpdateOutcome,Error> in
                    guard let value=Self.evaluate(data,currentVersion:self.currentVersion,currentBuild:self.currentBuild,systemVersion:self.systemVersion) else { return .failure(MothUpdateError.invalidRelease) }
                    return .success(value)
                }
                self.legacyChecking=false
                guard self.installer == nil || generation == self.manualInstallCheckGeneration else { self.onStateChange?(); return }
                switch outcome {
                case .success(.noPublicRelease):self.status=localized("No public release is available yet.")
                case .success(.upToDate):self.status=localized("Moth is up to date.")
                case .success(.available(let release)):self.status=localized("Moth {0} is available.", values: ["\(release.version)"])
                case .success(.requiresNewerSystem(let release)):self.status=Self.systemRequirement(release, detailed: false)
                case .failure:self.status=localized("Couldn’t check for updates.")
                }
                let announce: Bool
                if case .success(.available)=outcome { announce=true } else { announce=self.manualRequested }
                self.manualRequested=false;self.onStateChange?()
                if announce {
                    if self.installer != nil,case .success(.available)=outcome {
                        self.pendingInstallPrompt=true;self.presentPendingInstallPrompt()
                    } else if let presenter=self.presenter { presenter(outcome) } else { self.present(outcome) }
                }
            }
        }
    }
    private static func load(_ request: URLRequest,completion: @escaping (Result<Data,Error>)->Void) {
        let configuration=URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage=nil;configuration.urlCache=nil
        configuration.timeoutIntervalForRequest=12;configuration.timeoutIntervalForResource=15
        configuration.waitsForConnectivity=false
        let session=URLSession(configuration:configuration)
        session.dataTask(with:request) { data,response,error in
            defer { session.finishTasksAndInvalidate() }
            if let error { completion(.failure(error));return }
            guard let response=response as? HTTPURLResponse,response.statusCode==200,response.url?.scheme=="https",response.url?.host==Self.endpoint.host,let data else { completion(.failure(MothUpdateError.serviceUnavailable));return }
            completion(.success(data))
        }.resume()
    }
    private static func systemRequirement(_ release: MothRelease, detailed: Bool) -> String {
        guard let minimum = release.minimumSystemVersion, !minimum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return detailed
                ? localized("Moth {0} requires a newer version of macOS. Your installed copy can continue to be used.", values: [release.version])
                : localized("Moth {0} requires a newer version of macOS.", values: [release.version])
        }
        return detailed
            ? localized("Moth {0} requires macOS {1}. Your installed copy can continue to be used.", values: [release.version, minimum])
            : localized("Moth {0} requires macOS {1}.", values: [release.version, minimum])
    }

    private func present(_ result: Result<UpdateOutcome,Error>) {
        let alert=NSAlert();alert.alertStyle = .informational
        var download: URL?
        switch result {
        case .success(.available(let release)):
            alert.messageText=localized("A new version of Moth is available")
            alert.informativeText=localized("Moth {0}{1} is available. You’re using {2} ({3}).", values: ["\(release.version)", "\(release.commit.map { " (\($0))" } ?? "")", "\(currentVersion)", "\(MothBuild.identifier)"])
            alert.addButton(withTitle:localized("Download Update"));alert.addButton(withTitle:localized("Not Now"));download=release.download
        case .success(.requiresNewerSystem(let release)):
            alert.messageText=localized("This update requires a newer macOS version")
            alert.informativeText=Self.systemRequirement(release, detailed: true)
            alert.addButton(withTitle:localized("OK"))
        case .success(.upToDate):
            alert.messageText=localized("Moth is up to date");alert.informativeText=localized("You’re using Moth {0} ({1}).", values: ["\(currentVersion)", "\(MothBuild.identifier)"]);alert.addButton(withTitle:localized("OK"))
        case .success(.noPublicRelease):
            alert.messageText=localized("No public release is available yet");alert.informativeText=localized("Downloads will be available at getmoth.dev.");alert.addButton(withTitle:localized("OK"))
        case .failure(let error):
            alert.alertStyle = .warning;alert.messageText=localized("Couldn’t check for updates")
            alert.informativeText=(error is URLError) ? localized("Check your internet connection and try again."):error.localizedDescription
            alert.addButton(withTitle:localized("OK"))
        }
        let finish: (NSApplication.ModalResponse)->Void = { response in if response == .alertFirstButtonReturn,let download { NSWorkspace.shared.open(download) } }
        if let window=NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.attachedSheet==nil }) { alert.beginSheetModal(for:window,completionHandler:finish) }
        else { finish(alert.runModal()) }
    }
}

/// Sparkle owns its persistent automatic-update preferences. They are app-wide,
/// rather than duplicated into profile TOML or reset on every launch.
protocol MothUpdateInstalling: AnyObject {
    var onStateChange: (()->Void)? { get set }
    var status: String { get }
    var canCheckForUpdates: Bool { get }
    var automaticUpdatesEnabled: Bool { get set }
    func check(manual: Bool)
}

final class SparkleUpdateInstaller: NSObject, MothUpdateInstalling, SPUUpdaterDelegate {
    static let feedURL = URL(string:"https://getmoth.dev/updates/appcast.xml")!
    static var isOfficialSignedHost: Bool {
        guard Bundle.main.bundleIdentifier == "dev.getmoth.Moth" else { return false }
        var running: SecCode?,code: SecStaticCode?,raw: CFDictionary?
        guard SecCodeCopySelf([], &running) == errSecSuccess,let running,
              SecCodeCheckValidity(running,[],nil) == errSecSuccess,
              SecCodeCopyStaticCode(running,[],&code) == errSecSuccess,let code,
              SecCodeCopySigningInformation(code,SecCSFlags(rawValue:kSecCSSigningInformation),&raw) == errSecSuccess,
              let info = raw as? [String:Any] else { return false }
        return info[kSecCodeInfoTeamIdentifier as String] as? String == "2DGZBJB93C"
    }
    static func validConfiguration(_ info: [String:Any]) -> Bool {
        guard let feed = info["SUFeedURL"] as? String,URL(string:feed) == feedURL,
              let key = info["SUPublicEDKey"] as? String,let bytes = Data(base64Encoded:key),bytes.count == 32,
              bytes.contains(where: { $0 != 0 }) else { return false }
        return (info["SUVerifyUpdateBeforeExtraction"] as? Bool) == true
            && (info["SURequireSignedFeed"] as? Bool) == true
            && (info["SUAllowsPackageUpdates"] as? Bool) == false
    }
    var onStateChange: (()->Void)?
    private(set) var status = ""
    private var controller: SPUStandardUpdaterController!
    private var observation: NSKeyValueObservation?
    private let willRelaunch: ()->Void
    private let cycleFinished: ()->Void
    var canCheckForUpdates: Bool { controller.updater.canCheckForUpdates }
    var automaticUpdatesEnabled: Bool {
        get { controller.updater.automaticallyDownloadsUpdates }
        set {
            // This setter runs only in response to an explicit settings change.
            controller.updater.automaticallyChecksForUpdates = newValue
            controller.updater.automaticallyDownloadsUpdates = newValue
            onStateChange?()
        }
    }
    init?(bundle: Bundle = .main,willRelaunch: @escaping ()->Void = {},cycleFinished: @escaping ()->Void = {}) {
        guard Self.validConfiguration(bundle.infoDictionary ?? [:]) else { return nil }
        self.willRelaunch = willRelaunch; self.cycleFinished = cycleFinished
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater:false,updaterDelegate:self,userDriverDelegate:nil)
        do { try controller.updater.start() }
        catch { NSLog("Moth in-app updater could not start: %@",error.localizedDescription); return nil }
        observation = controller.updater.observe(\.canCheckForUpdates,options:[.new]) { [weak self] _,_ in
            DispatchQueue.main.async { self?.onStateChange?() }
        }
    }
    func check(manual: Bool) {
        if manual {
            status = localized("Checking for updates…"); onStateChange?(); controller.checkForUpdates(nil)
        } else if !controller.updater.sessionInProgress {
            controller.updater.checkForUpdatesInBackground()
        }
    }
    func feedURLString(for updater: SPUUpdater) -> String? {
        #if MOTH_UPDATER_E2E
        return MothUpdaterE2E.feed.absoluteString
        #else
        return Self.feedURL.absoluteString
        #endif
    }
    func updater(_ updater: SPUUpdater,didFindValidUpdate item: SUAppcastItem) {
        status = localized("Moth {0} is available.", values: ["\(item.displayVersionString)"]); onStateChange?()
    }
    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        status = localized("Moth is up to date."); onStateChange?()
    }
    func updater(_ updater: SPUUpdater,willDownloadUpdate item: SUAppcastItem,with request: NSMutableURLRequest) {
        status = localized("Downloading Moth {0}…", values: ["\(item.displayVersionString)"]); onStateChange?()
    }
    func updater(_ updater: SPUUpdater,willInstallUpdateOnQuit item: SUAppcastItem,immediateInstallationBlock immediateInstallHandler: @escaping ()->Void) -> Bool {
        status = localized("Moth {0} is ready to install when you quit.", values: ["\(item.displayVersionString)"]); onStateChange?()
        // Never invoke the immediate handler automatically: terminal sessions
        // must not be interrupted by a background update.
        return false
    }
    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        willRelaunch()
    }
    func updater(_ updater: SPUUpdater,didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,error: Error?) {
        cycleFinished()
        if let error = error as NSError?,!(error.domain == SUSparkleErrorDomain && error.code == SUError.noUpdateError.rawValue) {
            status = localized("Couldn’t complete the update. Try Check for Updates again.")
        }
        onStateChange?()
    }
}

extension App {
    @objc func checkForUpdates(_ sender: Any?) { updateChecker.check(manual:true) }
}
