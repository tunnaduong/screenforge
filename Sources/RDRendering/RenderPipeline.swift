import Foundation
import Metal
import os
import RDCore

/// Compiled pipeline states for every (pixel layout × filter) combination.
public final class RenderPipeline: @unchecked Sendable {
    public static let colorPixelFormat: MTLPixelFormat = .bgra8Unorm

    struct Key: Hashable {
        let layout: TextureManager.Layout
        let bicubic: Bool
    }

    private let states: [Key: any MTLRenderPipelineState]
    public let linearSampler: any MTLSamplerState
    /// Alpha-blended pipeline for the remote pointer.
    let cursorState: any MTLRenderPipelineState

    private static let libraryCache = OSAllocatedUnfairLock<[ObjectIdentifier: any MTLLibrary]>(initialState: [:])

    public init(device: any MTLDevice) throws {
        let library = try Self.library(for: device)
        var states: [Key: any MTLRenderPipelineState] = [:]
        for bicubic in [false, true] {
            let constants = MTLFunctionConstantValues()
            var flag = bicubic
            constants.setConstantValue(&flag, type: .bool, index: 0)
            let vertex = try library.makeFunction(name: "rd_vertex", constantValues: constants)
            for layout in [TextureManager.Layout.yCbCr, .bgra] {
                let name = layout == .yCbCr ? "rd_fragment_ycbcr" : "rd_fragment_bgra"
                let fragment = try library.makeFunction(name: name, constantValues: constants)
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.label = "\(name)\(bicubic ? "+bicubic" : "")"
                descriptor.vertexFunction = vertex
                descriptor.fragmentFunction = fragment
                descriptor.colorAttachments[0].pixelFormat = Self.colorPixelFormat
                do {
                    states[Key(layout: layout, bicubic: bicubic)] = try device.makeRenderPipelineState(descriptor: descriptor)
                } catch {
                    throw RenderError.pipelineCreationFailed(error.localizedDescription)
                }
            }
        }
        self.cursorState = try Self.makeCursorPipeline(library: library, device: device)
        self.states = states

        let sampler = MTLSamplerDescriptor()
        sampler.minFilter = .linear
        sampler.magFilter = .linear
        sampler.sAddressMode = .clampToEdge
        sampler.tAddressMode = .clampToEdge
        guard let linear = device.makeSamplerState(descriptor: sampler) else {
            throw RenderError.pipelineCreationFailed("sampler")
        }
        linearSampler = linear
    }

    func state(layout: TextureManager.Layout, bicubic: Bool) -> (any MTLRenderPipelineState)? {
        states[Key(layout: layout, bicubic: bicubic)]
    }

    private static func makeCursorPipeline(library: any MTLLibrary, device: any MTLDevice) throws -> any MTLRenderPipelineState {
        let constants = MTLFunctionConstantValues()
        var flag = false
        constants.setConstantValue(&flag, type: .bool, index: 0)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "rd_cursor"
        descriptor.vertexFunction = try library.makeFunction(name: "rd_vertex", constantValues: constants)
        descriptor.fragmentFunction = try library.makeFunction(name: "rd_fragment_cursor", constantValues: constants)
        guard let attachment = descriptor.colorAttachments[0] else { throw RenderError.pipelineCreationFailed("no color attachment") }
        attachment.pixelFormat = Self.colorPixelFormat
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        do {
            return try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            throw RenderError.pipelineCreationFailed("cursor: \(error.localizedDescription)")
        }
    }

    /// Shader sources ship as package resources and are compiled once per device.
    static func library(for device: any MTLDevice) throws -> any MTLLibrary {
        let key = ObjectIdentifier(device)
        if let cached = libraryCache.withLock({ $0[key] }) { return cached }
        let source = try shaderSource()
        let options = MTLCompileOptions()
        let library: any MTLLibrary
        do {
            library = try device.makeLibrary(source: source, options: options)
        } catch {
            throw RenderError.pipelineCreationFailed("shader compile: \(error.localizedDescription)")
        }
        libraryCache.withLock { $0[key] = library }
        return library
    }

    static func shaderSource() throws -> String {
        // Order matters: Scaling.metal defines helpers used by RemoteDesktop.metal.
        let files = ["Scaling", "RemoteDesktop"]
        var source = ""
        for name in files {
            guard let url = Bundle.module.url(forResource: name, withExtension: "metal", subdirectory: "Shaders")
                ?? Bundle.module.url(forResource: name, withExtension: "metal"),
                let text = try? String(contentsOf: url, encoding: .utf8)
            else { throw RenderError.shaderSourceMissing }
            source += text + "\n"
        }
        return source
    }
}
