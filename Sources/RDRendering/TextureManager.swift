import CoreVideo
import Foundation
import Metal

public enum RenderError: Error, LocalizedError {
    case noMetalDevice
    case shaderSourceMissing
    case pipelineCreationFailed(String)
    case textureCacheFailed(CVReturn)
    case unsupportedPixelFormat(OSType)
    case commandBufferUnavailable

    public var errorDescription: String? {
        switch self {
        case .noMetalDevice: "Metal is not available on this device."
        case .shaderSourceMissing: "Renderer shaders are missing from the app bundle."
        case let .pipelineCreationFailed(reason): "Could not create render pipeline: \(reason)"
        case let .textureCacheFailed(code): "Texture cache error \(code)."
        case let .unsupportedPixelFormat(f): "Unsupported pixel format \(f)."
        case .commandBufferUnavailable: "Could not create a Metal command buffer."
        }
    }
}

/// Zero-copy bridge from IOSurface-backed `CVPixelBuffer`s to `MTLTexture`s.
///
/// `CVMetalTextureCache` recycles texture objects for the same IOSurfaces, so steady-state rendering
/// allocates nothing. The returned `CVMetalTexture` references must be kept alive until the GPU has
/// finished with the textures (the renderer retains them in the command buffer completion handler).
public final class TextureManager: @unchecked Sendable {
    public enum Layout: Equatable {
        case yCbCr // two planes: r8 luma + rg8 chroma
        case bgra // one plane
    }

    public struct Planes: @unchecked Sendable {
        public let layout: Layout
        public let textures: [any MTLTexture]
        /// Retains the CoreVideo wrappers while the GPU uses the textures.
        let cvTextures: [CVMetalTexture]
    }

    private let cache: CVMetalTextureCache

    public init(device: any MTLDevice) throws {
        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else { throw RenderError.textureCacheFailed(status) }
        self.cache = cache
    }

    public func textures(for pixelBuffer: CVPixelBuffer) throws -> Planes {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            let luma = try texture(pixelBuffer, plane: 0, format: .r8Unorm)
            let chroma = try texture(pixelBuffer, plane: 1, format: .rg8Unorm)
            return Planes(layout: .yCbCr, textures: [luma.1, chroma.1], cvTextures: [luma.0, chroma.0])
        case kCVPixelFormatType_32BGRA:
            let plane = try texture(pixelBuffer, plane: 0, format: .bgra8Unorm)
            return Planes(layout: .bgra, textures: [plane.1], cvTextures: [plane.0])
        default:
            throw RenderError.unsupportedPixelFormat(format)
        }
    }

    private func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) throws -> (CVMetalTexture, any MTLTexture) {
        let planar = CVPixelBufferIsPlanar(buffer)
        let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, buffer, nil, format, width, height, plane, &cvTexture
        )
        guard status == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else {
            throw RenderError.textureCacheFailed(status)
        }
        return (cvTexture, texture)
    }

    /// Releases cached textures that are no longer referenced (call on resolution change / memory pressure).
    public func flush() {
        CVMetalTextureCacheFlush(cache, 0)
    }
}
