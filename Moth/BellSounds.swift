// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit

/// Stable configuration identifiers keep bundled sounds independent of the
/// application's installation path. Existing system names and file paths work.
enum BellSounds {
    struct Choice {
        let id: String
        let title: String
        let fileURL: URL
    }
    struct Group {
        let title: String
        let choices: [Choice]
    }

    static let system = choices(in:URL(fileURLWithPath:"/System/Library/Sounds",isDirectory:true),prefix:"")
    static let moth: [Choice] = {
        guard let resources = Bundle.main.resourceURL else { return [] }
        return choices(in:resources.appendingPathComponent("Bell Sounds",isDirectory:true),prefix:"moth:")
    }()
    static let groups = [Group(title:"macOS",choices:system),Group(title:"Moth",choices:moth)]

    /// Return a separate player so different terminal panes keep their own volume
    /// and playback state, including when the configured sound is a system name.
    static func sound(for id: String) -> NSSound? {
        if let choice = (system+moth).first(where: { $0.id == id }) {
            return NSSound(contentsOf:choice.fileURL,byReference:true)
        }
        // Unrecognized bundled identifiers must not accidentally resolve to a
        // similarly named system or user sound.
        if id.hasPrefix("moth:") { return nil }
        if id.hasPrefix("/") { return NSSound(contentsOfFile:id,byReference:true) }
        return NSSound(named:NSSound.Name(id))?.copy() as? NSSound
    }

    private static func choices(in directory: URL,prefix: String) -> [Choice] {
        let extensions: Set<String> = ["aif","aiff","wav","wave","caf","mp3","m4a","aac","au","snd"]
        let files = (try? FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:[.isRegularFileKey],options:.skipsHiddenFiles)) ?? []
        var seen: Set<String> = []
        return files.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }.compactMap { url in
            guard extensions.contains(url.pathExtension.lowercased()),
                  (try? url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true else { return nil }
            let title = url.deletingPathExtension().lastPathComponent, id = prefix+title
            guard seen.insert(id).inserted else { return nil }
            return Choice(id:id,title:title,fileURL:url)
        }
    }
}
