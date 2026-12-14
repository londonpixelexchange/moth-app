#if os(macOS)
import AppKit
import Metal

/// Immutable pipeline compiled only for an explicit local menu choice.
public final class TerminalEffect {
    public enum Preset: String,CaseIterable {
        case phosphor = "Phosphor Persistence"
        case bloom = "Bloom"
        case curve = "CRT Curvature"
        case lines = "Scanlines"
        case grain = "Film Grain"
        case fringe = "Chromatic Aberration"
        case crt = "Soft CRT"
    }
    public let name:String
    public let fragmentBody:String
    let pipeline: MTLRenderPipelineState
    let history: Bool
    public let usesTextInk:Bool
    public convenience init(_ preset:Preset) throws {
        var body = ""
        if preset == .curve || preset == .crt {
            body += """
            float2 d = uv * 2.0 - 1.0;
            uv += d * dot(d,d) * 0.008 * strength;
            if (any(uv<0.0) || any(uv>1.0)) return float4(0);
            color = screen.sample(linearSampler,uv);

            """
        }
        if preset == .bloom || preset == .crt {
            body += """
            // Gather near and far samples so even thin strokes have a halo.
            float3 glow = float3(0);
            for (int i=-2; i<=2; ++i) for (int j=-2; j<=2; ++j) {
                float2 offset = float2(i,j);
                float radius = dot(offset,offset);
                float3 tap = screen.sample(linearSampler,uv+offset*(1.3+0.20*radius)/resolution).rgb;
                glow += max(tap-0.18,0.0)/(1.0+0.4*radius);
            }
            float3 halo = min(glow*(0.24*strength),float3(1.0));
            color.rgb += halo*(1.0-color.rgb);
            color.a = max(color.a,max(color.r,max(color.g,color.b)));

            """
        }
        if preset == .fringe || preset == .crt {
            let pixels = preset == .crt ? "1.25" : "2.5"
            body += """
            float2 shift = float2(\(pixels)*strength/resolution.x,0);
            color.r = mix(color.r,screen.sample(linearSampler,uv+shift).r,0.85);
            color.b = mix(color.b,screen.sample(linearSampler,uv-shift).b,0.85);
            color.a = max(color.a,max(color.r,color.b));

            """
        }
        if preset == .lines || preset == .crt {
            let opacity = preset == .crt ? "0.28" : "0.53"
            body += """
            // The pane background is composited underneath this texture.
            float band = smoothstep(-0.3,0.85,cos(position.y*1.2566371));
            float shade = band*strength*\(opacity);
            color = mix(color,float4(0,0,0,1),shade);

            """
        }
        if preset == .grain {
            body += """
            float2 seed = floor(position.xy)+floor(time*24.0);
            float3 p = fract(seed.xyx*0.1031);
            p += dot(p,p.yzx+33.33);
            float noise = fract((p.x+p.y)*p.z)*2.0-1.0;
            float speck = step(0.0,noise);
            color = mix(color,float4(float3(speck),1),abs(noise)*strength*0.20);

            """
        }
        if preset == .phosphor {
            body += """
            float4 old = previous.sample(linearSampler,uv);
            // Strength controls the lifetime, independent of the refresh rate.
            float decay = exp(-delta/mix(0.015,0.145,strength));
            if (distance(old,background)>distance(color,background))
                color = mix(color,old,decay);

            """
        }
        try self.init(name:preset.rawValue,body:body+"return color;",usesHistory:preset == .phosphor)
    }
    public init(name:String,body:String,usesHistory:Bool = true) throws {
        guard let device = MTLCreateSystemDefaultDevice(),!body.isEmpty,body.utf8.count <= 65536 else {
            throw NSError(domain:"Metal",code:1,userInfo:[NSLocalizedDescriptionKey:"A Metal device and a shader of 1–65,536 bytes are required."])
        }
        usesTextInk = body.contains("textInk")
        let inkDeclaration = usesTextInk ? "float4 textInk = mothInkTexture.sample(linearSampler,uv);" : ""
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 mothVertex(uint i [[vertex_id]]) {
            return float4(i==1 ? 3.0 : -1.0,i==2 ? 3.0 : -1.0,0.0,1.0);
        }
        fragment float4 mothEffect(float4 position [[position]],
            texture2d<float> screen [[texture(0)]],texture2d<float> previous [[texture(1)]],
            texture2d<float> mothInkTexture [[texture(2)]],
            constant float4 *params [[buffer(0)]]) {
            constexpr sampler linearSampler(coord::normalized,address::clamp_to_edge,filter::linear);
            float2 resolution = params[0].xy;
            float time = params[0].z, delta = params[0].w;
            float2 cursor = params[1].xy;
            float strength = params[1].z;
            float4 foreground = params[2], background = params[3];
            float2 uv = position.xy/resolution;
            float4 color = screen.sample(linearSampler,uv);
            \(inkDeclaration)
            #line 1 "Fragment"
            \(body)
        }
        """
        let library = try device.makeLibrary(source:source,options:nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.vertexFunction = library.makeFunction(name:"mothVertex")
        descriptor.fragmentFunction = library.makeFunction(name:"mothEffect")
        pipeline = try device.makeRenderPipelineState(descriptor:descriptor)
        self.name = name
        self.fragmentBody = body
        self.history = usesHistory
    }
}

/// A private pair of textures for one offscreen export. Input and output are premultiplied BGRA.
public final class RecordedEffect {
    private let queue:MTLCommandQueue
    private let input:MTLTexture
    private let ink:MTLTexture?
    private var target:MTLTexture
    private var previous:MTLTexture?
    private let effect:TerminalEffect
    private var stamp:Double?
    public init(effect:TerminalEffect,width:Int,height:Int) throws {
        let device = effect.pipeline.device
        guard width > 0,height > 0,width <= 8192,height <= 8192,width*height <= 16_777_216,
              let queue = device.makeCommandQueue() else { throw ScreenHistoryError.limit }
        self.effect = effect
        self.queue = queue
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:width,height:height,mipmapped:false)
        d.usage = [.renderTarget,.shaderRead]
        d.storageMode = .shared
        guard let a = device.makeTexture(descriptor:d),let b = device.makeTexture(descriptor:d) else { throw ScreenHistoryError.limit }
        ink = effect.usesTextInk ? device.makeTexture(descriptor:d) : nil
        guard !effect.usesTextInk || ink != nil else { throw ScreenHistoryError.limit }
        input = a
        target = b
        if effect.history {
            previous = device.makeTexture(descriptor:d)
            guard previous != nil else { throw ScreenHistoryError.limit }
        }
    }
    public func process(_ pixels:UnsafeMutableRawPointer,stride:Int,seconds:Double,strength:Float,cursor:CGPoint,textInk:CGContext? = nil) throws {
        let region = MTLRegionMake2D(0,0,input.width,input.height)
        guard stride >= input.width*4,let command = queue.makeCommandBuffer() else { throw ScreenHistoryError.limit }
        input.replace(region:region,mipmapLevel:0,withBytes:pixels,bytesPerRow:stride)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard let enc = command.makeRenderCommandEncoder(descriptor:pass) else { throw ScreenHistoryError.limit }
        let params:[SIMD4<Float>] = [
            SIMD4(Float(input.width),Float(input.height),Float(seconds),Float(seconds-(stamp ?? seconds))),
            SIMD4(Float(cursor.x),Float(cursor.y),strength,0),SIMD4(1,1,1,1),SIMD4(0,0,0,1)]
        enc.setRenderPipelineState(effect.pipeline)
        enc.setFragmentTexture(input,index:0)
        if let ink {
            guard let textInk,let bytes = textInk.data,textInk.width == input.width,textInk.height == input.height,
                  textInk.bytesPerRow >= input.width*4 else { enc.endEncoding();throw ScreenHistoryError.invalid }
            textInk.flush()
            ink.replace(region:region,mipmapLevel:0,withBytes:bytes,bytesPerRow:textInk.bytesPerRow)
            enc.setFragmentTexture(ink,index:2)
        }
        enc.setFragmentTexture(stamp == nil ? input : previous ?? input,index:1)
        enc.setFragmentBytes(params,length:MemoryLayout<SIMD4<Float>>.stride*params.count,index:0)
        enc.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
        enc.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw command.error ?? ScreenHistoryError.limit }
        target.getBytes(pixels,bytesPerRow:stride,from:region,mipmapLevel:0)
        if let last = previous { previous = target; target = last }
        stamp = seconds
    }
}

/// Texture state belongs exclusively to the serial renderer queue.
final class TerminalEffectPass {
    private var current: MTLTexture?
    private(set) var ink:MTLTexture?
    private var previous: MTLTexture?
    private var program: TerminalEffect?
    private var stamp: Double = 0
    private var started: Double = 0
    func clear() {
        current = nil
        ink = nil
        previous = nil
        program = nil
        stamp = 0
    }
    func input(_ effect:TerminalEffect?,target:MTLTexture) -> MTLTexture? {
        guard let effect, effect.pipeline.device.registryID == target.device.registryID,
              target.width*target.height <= 16_777_216 else {
            if current != nil { clear() }
            return nil
        }
        if effect !== program || current?.width != target.width || current?.height != target.height {
            clear()
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:target.width,height:target.height,mipmapped:false)
            descriptor.storageMode = .private
            descriptor.usage = [.renderTarget,.shaderRead]
            current = target.device.makeTexture(descriptor:descriptor)
            if effect.usesTextInk {
                ink = target.device.makeTexture(descriptor:descriptor)
                guard ink != nil,current != nil else { clear();return nil }
            }
            if effect.history { previous = target.device.makeTexture(descriptor:descriptor) }
            program = effect
            started = ProcessInfo.processInfo.systemUptime
        }
        return current
    }
    func encode(_ command:MTLCommandBuffer,target:MTLTexture,frame:MetalRenderFrame) -> Bool {
        guard let program,let current else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor:pass) else { return false }
        let persistence = program.name == TerminalEffect.Preset.phosphor.rawValue
        let elapsed = stamp == 0 ? 0 : max(0,now-stamp)
        // After idle, the old glyphs were on screen right until this update.
        let dt = persistence ? min(elapsed,1.0/30) : elapsed
        let reset = stamp == 0 || (persistence && frame.effectOptions.w == 0)
        let params = [SIMD4<Float>(Float(target.width),Float(target.height),Float(now-started),Float(dt)),
                      frame.effectOptions,frame.foreground,frame.background]
        encoder.setRenderPipelineState(program.pipeline)
        encoder.setFragmentTexture(current,index:0)
        if let ink { encoder.setFragmentTexture(ink,index:2) }
        encoder.setFragmentTexture(reset ? current : previous ?? current,index:1)
        encoder.setFragmentBytes(params,length:MemoryLayout<SIMD4<Float>>.stride*params.count,index:0)
        encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
        encoder.endEncoding()
        if let previous {
            guard let blit = command.makeBlitCommandEncoder() else { return false }
            blit.copy(from:target,to:previous)
            blit.endEncoding()
        }
        stamp = now
        return true
    }
}
#endif
