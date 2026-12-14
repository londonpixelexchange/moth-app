// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftTerm

extension App {
    func addEffects(to menu:NSMenu) {
        let item = NSMenuItem(title:localized("Metal Effects"),action:nil,keyEquivalent:"")
        let effects = NSMenu(title:item.title)
        item.submenu = effects
        menu.addItem(item)
        func entry(_ label:String,_ action:Selector,_ tag:Int = 0) {
            let choice = NSMenuItem(title:tag > 0 ? label : localized(label),action:action,keyEquivalent:"")
            choice.target = self
            choice.tag = tag
            effects.addItem(choice)
        }
        entry("Off",#selector(selectEffect(_:)))
        for (i,effect) in TerminalEffect.Preset.allCases.enumerated() {
            entry(effect.rawValue,#selector(selectEffect(_:)),i+1)
        }
        effects.addItem(.separator())
        entry("Custom Shader Editor…",#selector(editShader(_:)))
        entry("Load Local Shader…",#selector(selectEffect(_:)),-1)
        effects.addItem(.separator())
        entry("Load Effect Preset…",#selector(loadMetalPreset(_:)))
        entry("Save Effect Preset…",#selector(saveMetalPreset(_:)))
        effects.addItem(.separator())
        for level in [25,50,80,100] { entry(String(format:localized("Strength %d%%"),level),#selector(effectStrength(_:)),level) }
    }
    func validateEffect(_ item:NSMenuItem) -> Bool {
        guard let t = active?.workspace.active?.terminal else { return false }
        if item.action == #selector(effectStrength(_:)) {
            item.state = Int((t.effectStrength*100).rounded()) == item.tag ? .on : .off
            return t.usesGPU && t.terminalEffect != nil
        }
        if item.tag == -1 { item.title = localized(t.terminalEffect?.name == "Local shader" ? "Replace Local Shader…" : "Load Local Shader…") }
        item.state = (item.tag == 0 ? t.terminalEffect == nil : t.terminalEffect?.name == (item.tag < 0 ? "Local shader" : item.title)) ? .on : .off
        item.toolTip = t.usesGPU ? localized("Applies to this pane until closed") : localized("Enable Metal in Settings → Advanced")
        return t.usesGPU || item.tag == 0
    }
    @objc func editShader(_ sender:Any?) {
        guard let terminal = active?.workspace.active?.terminal,terminal.usesGPU else { return }
        guard let parent = terminal.window,parent.attachedSheet == nil else { return }
        let editor = ShaderEditor(effect:terminal.terminalEffect)
        editor.present(on:parent) { [weak terminal] effect in
            terminal?.terminalEffect = effect
        }
    }
    @objc func effectStrength(_ item:NSMenuItem) {
        active?.workspace.active?.terminal.effectStrength = Float(item.tag)/100
    }
    @objc func selectEffect(_ item:NSMenuItem) {
        guard let t = active?.workspace.active?.terminal else { return }
        do {
            if item.tag == 0 { t.terminalEffect = nil; return }
            if item.tag > 0 {
                t.terminalEffect = try TerminalEffect(TerminalEffect.Preset.allCases[item.tag-1])
                return
            }
            let panel = NSOpenPanel()
            panel.message = localized("Choose a trusted Metal fragment body. The shader runs locally on this pane’s GPU surface until disabled.")
            panel.prompt = localized("Compile and Apply")
            guard panel.runModal() == .OK,let url = panel.url else { return }
            guard try url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else {
                throw Configuration.invalid(localized("Choose a local text file."))
            }
            let handle = try FileHandle(forReadingFrom:url)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount:65537),data.count <= 65536,let source = String(data:data,encoding:.utf8) else {
                throw Configuration.invalid(localized("Choose a UTF-8 Metal fragment body up to 64 KiB."))
            }
            t.terminalEffect = try TerminalEffect(name:"Local shader",body:source)
        } catch { showError(error) }
    }
}

final class ShaderEditor:NSObject,NSWindowDelegate,NSTextViewDelegate {
    static let examples:[(title:String,body:String)] = [
        ("Monochrome","""
        float y = dot(textInk.rgb, float3(0.2126, 0.7152, 0.0722));
        return float4(color.rgb + (float3(y) - textInk.rgb) * strength, color.a);
        """),
        ("Amber Monitor","""
        // Keep dark strokes dark on light backgrounds.
        float y = dot(textInk.rgb, float3(0.213, 0.715, 0.072));
        float tone = smoothstep(0.22, 0.78, y / max(textInk.a, 0.001));
        float3 dark = float3(0.54, 0.18, 0.0);
        float3 light = float3(1.0, 0.72, 0.18);
        float3 amber = mix(dark, light, tone) * textInk.a;
        return float4(color.rgb + (amber - textInk.rgb) * strength, color.a);
        """),
        ("Spectrum","""
        float3 phase = float3(0.0, 0.3333, 0.6667);
        float3 wave = abs(fract(uv.x + phase) * 6.0 - 3.0);
        float3 hue = clamp(wave - 1.0, 0.0, 1.0);
        float y = dot(textInk.rgb, float3(0.213, 0.715, 0.072));
        float tone = smoothstep(0.22, 0.78, y / max(textInk.a, 0.001));
        // Saturated ink, with less green to keep light panes readable.
        float3 dark = hue * 0.85 / (1.0 + 1.4*hue.g + 0.35*hue.r);
        float3 light = 0.52 + 0.48 * hue;
        float3 tint = mix(dark, light, tone) * textInk.a;
        return float4(color.rgb + (tint - textInk.rgb) * strength, color.a);
        """),
        ("Ripple","""
        float wave = sin(uv.y * 50.0 + time * 3.0);
        uv.x += 8.0 * wave * strength / resolution.x;
        return screen.sample(linearSampler, uv);
        """)
    ]
    let panel = NSPanel(contentRect:NSRect(x:0,y:0,width:836,height:482),
                        styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
    let choices = NSMenu()
    let examplesButton = NSButton(title:localized("Load Example"),target:nil,action:nil)
    let source = NSTextView()
    private let diagnostics = NSTextView()
    private let errors = NSScrollView()
    private var result:TerminalEffect?

    init(effect:TerminalEffect?) {
        super.init()
        panel.title = localized("Custom Metal Shader")
        panel.contentMinSize = NSSize(width:680,height:408)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let root = panel.contentView!
        func label(_ text:String,_ size:CGFloat,_ weight:NSFont.Weight = .regular) -> NSTextField {
            let field = NSTextField(labelWithString:text)
            field.font = .systemFont(ofSize:size,weight:weight)
            return field
        }
        let header = label(localized("Fragment body"),15,.semibold)
        examplesButton.bezelStyle = .rounded
        examplesButton.image = NSImage(systemSymbolName:"chevron.down",accessibilityDescription:nil)
        examplesButton.imagePosition = .imageTrailing
        examplesButton.target = self
        examplesButton.action = #selector(showExamples)
        choices.autoenablesItems = false
        for (i,sample) in Self.examples.enumerated() {
            let item = choices.addItem(withTitle:sample.title,action:#selector(loadExample(_:)),keyEquivalent:"")
            item.target = self
            item.tag = i
        }
        examplesButton.toolTip = localized("Replace the fragment body. Undo restores your draft.")
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.layer?.masksToBounds = true
        scroll.layer?.borderWidth = 0.5
        scroll.layer?.borderColor = NSColor.separatorColor.cgColor
        source.frame = NSRect(x:0,y:0,width:540,height:300)
        source.delegate = self
        source.isRichText = false
        source.isAutomaticQuoteSubstitutionEnabled = false
        source.isAutomaticDashSubstitutionEnabled = false
        source.isAutomaticTextReplacementEnabled = false
        source.isAutomaticSpellingCorrectionEnabled = false
        source.allowsUndo = true
        source.font = .monospacedSystemFont(ofSize:13,weight:.regular)
        source.isVerticallyResizable = true
        source.autoresizingMask = [.width]
        source.setAccessibilityLabel(localized("Metal fragment body"))
        if let effect,effect.name == "Local shader" { source.string = effect.fragmentBody }
        else { source.string = Self.examples[0].body }
        source.textContainerInset = NSSize(width:12,height:16)
        source.isHorizontallyResizable = false
        source.maxSize = NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        source.textContainer?.containerSize = source.maxSize
        source.textContainer?.widthTracksTextView = true
        source.isAutomaticTextCompletionEnabled = false
        source.isContinuousSpellCheckingEnabled = false
        source.isAutomaticLinkDetectionEnabled = false
        scroll.documentView = source
        let reference = NSStackView()
        reference.orientation = .vertical
        reference.alignment = .leading
        reference.spacing = 4
        for (title,names) in [
            (localized("Colour"),"color, textInk\nforeground\nbackground, strength"),
            (localized("Coordinates"),"uv, position.xy\nresolution, cursor"),
            (localized("Timing"),"time, delta"),
            (localized("Textures"),"screen, previous\nlinearSampler"),
            (localized("Return value"),"premultiplied float4")
        ] {
            let heading = label(title,12,.semibold)
            let inputs = NSTextField(labelWithString:names)
            inputs.font = .monospacedSystemFont(ofSize:12,weight:.regular)
            inputs.textColor = .secondaryLabelColor
            inputs.isSelectable = true
            reference.addArrangedSubview(heading)
            reference.addArrangedSubview(inputs)
            reference.setCustomSpacing(14,after:inputs)
        }
        errors.hasVerticalScroller = true
        errors.isHidden = true
        diagnostics.isEditable = false
        diagnostics.font = .monospacedSystemFont(ofSize:12,weight:.regular)
        diagnostics.textColor = .systemRed
        diagnostics.autoresizingMask = [.width]
        diagnostics.isVerticallyResizable = true
        diagnostics.textContainer?.widthTracksTextView = true
        diagnostics.setAccessibilityLabel(localized("Compiler errors"))
        errors.documentView = diagnostics
        let body = NSStackView(views:[scroll,errors])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 8
        let cancel = NSButton(title:localized("Cancel"),target:self,action:#selector(cancelEditing))
        cancel.keyEquivalent = "\u{1b}"
        let apply = NSButton(title:localized("Compile and Apply"),target:self,action:#selector(applyShader))
        apply.keyEquivalent = "\r"
        apply.keyEquivalentModifierMask = [.command]
        apply.toolTip = localized("Compile and apply to this pane (⌘Return)")
        let note = label(localized("Runs on this pane. Only apply code you trust."),12)
        note.textColor = .secondaryLabelColor
        for view:NSView in [header,examplesButton,body,reference,note,cancel,apply] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            examplesButton.topAnchor.constraint(equalTo:root.topAnchor,constant:16),
            examplesButton.trailingAnchor.constraint(equalTo:body.trailingAnchor),
            header.leadingAnchor.constraint(equalTo:body.leadingAnchor),
            header.centerYAnchor.constraint(equalTo:examplesButton.centerYAnchor),
            body.topAnchor.constraint(equalTo:examplesButton.bottomAnchor,constant:12),
            body.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:20),
            body.bottomAnchor.constraint(equalTo:apply.topAnchor,constant:-16),
            scroll.widthAnchor.constraint(equalTo:body.widthAnchor),
            errors.widthAnchor.constraint(equalTo:body.widthAnchor),
            errors.heightAnchor.constraint(equalToConstant:76),
            reference.leadingAnchor.constraint(equalTo:body.trailingAnchor,constant:22),
            reference.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-20),
            reference.widthAnchor.constraint(equalToConstant:174),
            reference.topAnchor.constraint(equalTo:body.topAnchor,constant:4),
            apply.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-20),
            apply.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-16),
            cancel.trailingAnchor.constraint(equalTo:apply.leadingAnchor,constant:-8),
            cancel.centerYAnchor.constraint(equalTo:apply.centerYAnchor),
            note.leadingAnchor.constraint(equalTo:body.leadingAnchor),
            note.centerYAnchor.constraint(equalTo:apply.centerYAnchor)
        ])
        panel.initialFirstResponder = source
        highlight()
    }
    func present(on parent:NSWindow,apply:@escaping (TerminalEffect)->Void) {
        parent.beginSheet(panel) { [self] response in
            if response == .OK,let result { apply(result) }
        }
    }
    func windowShouldClose(_ sender:NSWindow) -> Bool { cancelEditing(); return false }
    @objc func cancelEditing() { panel.sheetParent?.endSheet(panel,returnCode:.cancel) }
    @objc func applyShader() {
        do {
            result = try compile()
            panel.sheetParent?.endSheet(panel,returnCode:.OK)
        } catch {
            errors.isHidden = false
            panel.contentView?.layoutSubtreeIfNeeded()
            diagnostics.frame = errors.contentView.bounds
            diagnostics.string = error.localizedDescription
            diagnostics.scrollRangeToVisible(NSRange(location:0,length:0))
            panel.makeFirstResponder(source)
        }
    }
    // Temporary attributes leave the plain text, selection and undo history intact.
    private static let tokens = try! NSRegularExpression(pattern:
        #"(//[^\n]*|/\*[\s\S]*?\*/)|\b(float[234]?|int|uint|bool|half[234]?|const|return|if|else|for)\b|\b([A-Za-z_]\w*)(?=\s*\()|\b\d+(?:\.\d*)?f?\b"#)
    private func highlight() {
        guard let layout = source.layoutManager else { return }
        let text = source.string, range = NSRange(location:0,length:text.utf16.count)
        layout.removeTemporaryAttribute(.foregroundColor,forCharacterRange:range)
        guard range.length <= 65536 else { return }
        for match in Self.tokens.matches(in:text,range:range) {
            let color:NSColor
            if match.range(at:1).location != NSNotFound { color = .secondaryLabelColor }
            else if match.range(at:2).location != NSNotFound { color = .systemPink }
            else if match.range(at:3).location != NSNotFound { color = .systemTeal }
            else { color = .systemOrange }
            layout.addTemporaryAttribute(.foregroundColor,value:color,forCharacterRange:match.range)
        }
    }
    func textDidChange(_ notification:Notification) {
        errors.isHidden = true
        highlight()
    }
    @objc private func showExamples() {
        choices.popUp(positioning:nil,at:NSPoint(x:0,y:examplesButton.isFlipped ? examplesButton.bounds.height+3 : -3),in:examplesButton)
    }
    @objc private func loadExample(_ sender:NSMenuItem) {
        let index = sender.tag
        guard Self.examples.indices.contains(index) else { return }
        panel.makeFirstResponder(source)
        source.insertText(Self.examples[index].body,replacementRange:NSRange(location:0,length:source.textStorage?.length ?? 0))
        source.scrollRangeToVisible(NSRange(location:0,length:0))
    }
    func compile() throws -> TerminalEffect {
        try TerminalEffect(name:"Local shader",body:source.string)
    }
}
