// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftTerm
import UniformTypeIdentifiers

struct TypePreset:Codable {
    var version = 1
    let fontName:String
    let fontSize:Double
    var typography:Configuration.Typography
    init(_ c:Configuration) {
        fontName = c.fontName
        fontSize = c.fontSize
        typography = c.typography
        typography.variations = c.typography.variations.filter { $0.key.hasPrefix(c.fontName+"/") }
    }
    func applying(to base:Configuration) throws -> Configuration {
        guard version == 1,!fontName.isEmpty,fontName.utf8.count <= 255,
              typography.variations.keys.allSatisfy({ $0.hasPrefix(fontName+"/") }),
              NSFont(name:fontName,size:14) != nil else {
            throw Configuration.invalid(localized("Check the typography preset version and install its font before applying it."))
        }
        var c = base
        c.fontName = fontName
        c.fontSize = fontSize
        c.typography = typography
        for (key,value) in base.typography.variations where !key.hasPrefix(fontName+"/") {
            c.typography.variations[key] = value
        }
        try c.validate()
        return c
    }
}

struct MetalPreset:Codable {
    var version = 1
    let name:String
    let strength:Float
    let source:String?
    init(_ effect:TerminalEffect,strength:Float) {
        self.strength = strength
        name = effect.name
        source = TerminalEffect.Preset(rawValue:name) == nil ? effect.fragmentBody : nil
    }
    func makeEffect(allowSource:Bool) throws -> TerminalEffect {
        guard version == 1,(0...1).contains(strength) else { throw Configuration.invalid(localized("Invalid effect strength or preset version.")) }
        if let preset = TerminalEffect.Preset(rawValue:name),source == nil { return try TerminalEffect(preset) }
        guard name == "Local shader",let source,allowSource else { throw Configuration.invalid(localized("Unsupported or unapproved shader.")) }
        return try TerminalEffect(name:name,body:source)
    }
}

extension App {
    private func savePreset<T:Encodable>(_ preset:T,name:String) throws {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = name+".json"
        guard panel.runModal() == .OK,let url = panel.url else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
        try encoder.encode(preset).write(to:url,options:.atomic)
    }
    private func readPreset<T:Decodable>(_ type:T.Type) throws -> T? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK,let url = panel.url else { return nil }
        let invalid = Configuration.invalid(localized("Choose a JSON preset of up to 512 KiB."))
        guard try url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else { throw invalid }
        let file = try FileHandle(forReadingFrom:url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount:524289),data.count <= 524288 else { throw invalid }
        return try JSONDecoder().decode(type,from:data)
    }
    @objc func saveTypePreset(_ sender:Any?) {
        do { try savePreset(TypePreset(active?.baseConfiguration ?? config),name:"Typography") }
        catch { showError(error) }
    }
    @objc func loadTypePreset(_ sender:Any?) {
        do {
            guard let preset = try readPreset(TypePreset.self) else { return }
            let target = active
            let c = try preset.applying(to:target?.baseConfiguration ?? config)
            let alert = NSAlert()
            alert.messageText = localized("Apply typography to {0}?", values: ["\(target?.profileSnapshot?.name ?? "Default")"])
            alert.informativeText = localized("{0} · {1} pt\nThis replaces the profile’s type settings and saves the change.", values: ["\(c.fontName)", "\(c.fontSize)"])
            let sample = NSTextField(labelWithString:"Aa 0O 1Il  →  !=  <=  { Moth }")
            sample.font = FontTypography.font(c)
            sample.sizeToFit()
            alert.accessoryView = sample
            alert.addButton(withTitle:localized("Apply and Save"))
            alert.addButton(withTitle:localized("Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn,active === target else { return }
            target?.zoomFontSize = nil
            changeActiveSettings {
                $0.fontName = c.fontName
                $0.fontSize = c.fontSize
                $0.typography = c.typography
            }
        } catch { showError(error) }
    }
    @objc func saveMetalPreset(_ sender:Any?) {
        guard let t = active?.workspace.active?.terminal,let effect = t.terminalEffect else { return }
        do { try savePreset(MetalPreset(effect,strength:t.effectStrength),name:effect.name) }
        catch { showError(error) }
    }
    @objc func loadMetalPreset(_ sender:Any?) {
        guard let t = active?.workspace.active?.terminal,t.usesGPU else { return }
        do {
            guard let preset = try readPreset(MetalPreset.self) else { return }
            var approved = false
            if preset.source != nil {
                let alert = NSAlert()
                alert.messageText = localized("Run a custom Metal shader?")
                alert.informativeText = localized("This preset contains code that will run on the GPU. Only load presets from a source you trust.")
                alert.addButton(withTitle:localized("Cancel"))
                alert.addButton(withTitle:localized("Compile and Apply"))
                guard alert.runModal() == .alertSecondButtonReturn else { return }
                approved = true
            }
            let effect = try preset.makeEffect(allowSource:approved)
            t.effectStrength = preset.strength
            t.terminalEffect = effect
        } catch { showError(error) }
    }
}
