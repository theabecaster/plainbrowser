import DesignSystem
import Metal
import Testing

/// The light on paper is written twice, once for shaders and once for pictures made on the CPU:
/// both give the same light for every slope.
@Suite struct PaperLightTests {
    @Test func flatPaperIsItsPicture() {
        #expect(abs(PaperLight.lit([0, 0, 1]) - 1) < 1e-6)
    }

    @Test func theLightIsTopLeft() {
        func lit(_ x: Float, _ y: Float) -> Float {
            let n = SIMD3(x, y, 1)
            return PaperLight.lit(n / (n * n).sum().squareRoot())
        }
        #expect(lit(-0.3, -0.3) > 1)
        #expect(lit(0.3, 0.3) < 1)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "needs a GPU"))
    func theShadersLightIsTheSame() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let library = try device.makeLibrary(source: """
            #include <metal_stdlib>
            using namespace metal;
            kernel void light(uint i [[thread_position_in_grid]], device const packed_float3* normals [[buffer(0)]], device float* out [[buffer(1)]]) {
                float3 n = float3(normals[i]);
            \(PaperLight.source)
                out[i] = lit;
            }
            """, options: nil)
        let pipeline = try device.makeComputePipelineState(function: #require(library.makeFunction(name: "light")))
        var normals: [SIMD3<Float>] = []
        for x in stride(from: Float(-2), through: 2, by: 0.25) {
            for y in stride(from: Float(-2), through: 2, by: 0.25) {
                let n = SIMD3(x, y, 1)
                normals.append(n / (n * n).sum().squareRoot())
            }
        }
        let flat = normals.flatMap { [$0.x, $0.y, $0.z] }
        let input = try #require(device.makeBuffer(bytes: flat, length: flat.count * 4))
        let output = try #require(device.makeBuffer(length: normals.count * 4))
        let commands = try #require(device.makeCommandQueue()?.makeCommandBuffer())
        let encoder = try #require(commands.makeComputeCommandEncoder())
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(input, offset: 0, index: 0)
        encoder.setBuffer(output, offset: 0, index: 1)
        encoder.dispatchThreads(MTLSize(width: normals.count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        let shader = UnsafeBufferPointer(start: output.contents().bindMemory(to: Float.self, capacity: normals.count), count: normals.count)
        for (n, value) in zip(normals, shader) { #expect(abs(PaperLight.lit(n) - value) < 1e-4) }
    }
}
