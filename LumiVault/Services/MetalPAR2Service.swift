import Foundation
import Metal
import os

/// GPU-accelerated PAR2 2.0 recovery block generation using Metal compute shaders.
/// Uses GF(2^16) arithmetic with log/antilog tables for PAR2-standard Reed-Solomon coding.
/// Falls back to nil initialization if Metal is unavailable.
final class MetalPAR2Service: @unchecked Sendable {
    private let device: MTLDevice
    private let pipeline: MTLComputePipelineState
    private let commandQueue: MTLCommandQueue
    private nonisolated(unsafe) let logTableBuffer: MTLBuffer
    private nonisolated(unsafe) let antilogTableBuffer: MTLBuffer

    /// Recovery rows each GPU thread accumulates. Must match `ROWS` in the shader.
    /// Each thread loads (and takes the log of) a source word once and applies it
    /// to this many rows, instead of every row re-reading the whole file.
    nonisolated static let rowsPerThread = 8

    /// Upper bound on GF multiplies per command buffer (~0.1 s on Apple silicon).
    /// Splitting the dispatch by recovery-row range is what lets generation report
    /// real progress, stop on cancellation, and stay clear of the GPU watchdog —
    /// a single dispatch for a multi-GB video ran for minutes with none of those.
    nonisolated static let workPerDispatch = 1 << 33

    /// Returns nil if Metal is unavailable (e.g., VM, old hardware).
    nonisolated init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            return nil
        }

        // Compile shader from source at runtime — avoids Metal Toolchain build requirement
        guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let function = library.makeFunction(name: "par2Generate"),
              let pipeline = try? device.makeComputePipelineState(function: function) else {
            return nil
        }

        // Upload GF(2^16) log and antilog tables (65536 × UInt16 = 128 KB each)
        let logTable = GF16.logTableBytes
        let antilogTable = GF16.antilogTableBytes

        guard let logBuf = logTable.withUnsafeBufferPointer({ ptr in
            device.makeBuffer(bytes: ptr.baseAddress!, length: ptr.count * 2, options: .storageModeShared)
        }) else { return nil }

        guard let antilogBuf = antilogTable.withUnsafeBufferPointer({ ptr in
            device.makeBuffer(bytes: ptr.baseAddress!, length: ptr.count * 2, options: .storageModeShared)
        }) else { return nil }

        self.device = device
        self.pipeline = pipeline
        self.commandQueue = commandQueue
        self.logTableBuffer = logBuf
        self.antilogTableBuffer = antilogBuf
    }

    struct PAR2Uniforms {
        var blockSize: UInt32       // in bytes (must be multiple of 2)
        var blockCount: UInt32
        var recoveryBlockCount: UInt32
        var symbolsPerBlock: UInt32 // blockSize / 2
    }

    /// A shared-storage buffer the caller fills with the (zero-padded) source data.
    /// Reading the file straight into it replaces the old load → pad → GPU-copy
    /// sequence, which held three copies of the file at once.
    nonisolated func makeSharedBuffer(length: Int) -> MTLBuffer? {
        guard length > 0, length <= device.maxBufferLength else { return nil }
        return device.makeBuffer(length: length, options: .storageModeShared)
    }

    /// Generate PAR2 2.0 recovery data on the GPU using GF(2^16) Reed-Solomon.
    /// `dataBuffer` holds `blockCount * blockSize` bytes of zero-padded source data.
    /// `bases` contains the Vandermonde base values for each source block (one per block).
    /// Returns the raw recovery bytes (recoveryBlockCount * blockSize), or nil when the
    /// GPU could not do the work (the caller falls back to the CPU path).
    /// Throws `CancellationError` when `cancelFlag` is raised between dispatches.
    nonisolated func generateRecoveryData(
        dataBuffer: MTLBuffer,
        blockSize: Int,
        blockCount: Int,
        recoveryBlockCount: Int,
        bases: [UInt16],
        onProgress: (@Sendable (Double) -> Void)? = nil,
        cancelFlag: OSAllocatedUnfairLock<Bool>? = nil
    ) throws -> Data? {
        let symbolsPerBlock = blockSize / 2
        let recoverySize = recoveryBlockCount * blockSize
        guard blockCount > 0, recoveryBlockCount > 0,
              dataBuffer.length >= blockCount * blockSize else { return nil }

        guard let recoveryBuffer = device.makeBuffer(length: recoverySize, options: .storageModeShared) else { return nil }

        // log(base) per source block, so the shader never takes it per thread. The
        // coefficient for (block b, exponent r) is antilog[(log(base_b) * r) mod 65535].
        let logTable = GF16.logTableBytes
        let logBases = bases.map { logTable[Int($0)] }
        guard let logBasesBuffer = logBases.withUnsafeBufferPointer({ ptr in
            device.makeBuffer(bytes: ptr.baseAddress!, length: ptr.count * 2, options: .storageModeShared)
        }) else { return nil }

        var uniforms = PAR2Uniforms(
            blockSize: UInt32(blockSize),
            blockCount: UInt32(blockCount),
            recoveryBlockCount: UInt32(recoveryBlockCount),
            symbolsPerBlock: UInt32(symbolsPerBlock)
        )

        let rows = Self.rowsPerThread
        let workPerRow = max(1, blockCount * symbolsPerBlock)
        let rowsPerDispatch = max(rows, (Self.workPerDispatch / workPerRow) / rows * rows)
        let threadgroupWidth = min(symbolsPerBlock, 256, pipeline.maxTotalThreadsPerThreadgroup)

        var rowStart = 0
        while rowStart < recoveryBlockCount {
            if let flag = cancelFlag, flag.withLock({ $0 }) { throw CancellationError() }

            let rowCount = min(rowsPerDispatch, recoveryBlockCount - rowStart)
            guard let commandBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeComputeCommandEncoder() else { return nil }

            var rowBase = UInt32(rowStart)
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(dataBuffer, offset: 0, index: 0)
            encoder.setBuffer(recoveryBuffer, offset: 0, index: 1)
            encoder.setBuffer(logTableBuffer, offset: 0, index: 2)
            encoder.setBuffer(antilogTableBuffer, offset: 0, index: 3)
            encoder.setBuffer(logBasesBuffer, offset: 0, index: 4)
            encoder.setBytes(&uniforms, length: MemoryLayout<PAR2Uniforms>.size, index: 5)
            encoder.setBytes(&rowBase, length: MemoryLayout<UInt32>.size, index: 6)

            // Thread grid: x = symbol position in a block, y = group of `rows` recovery rows.
            let gridSize = MTLSize(width: symbolsPerBlock, height: (rowCount + rows - 1) / rows, depth: 1)
            let threadgroupSize = MTLSize(width: threadgroupWidth, height: 1, depth: 1)
            encoder.dispatchThreads(gridSize, threadsPerThreadgroup: threadgroupSize)
            encoder.endEncoding()

            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()

            if commandBuffer.status == .error {
                return nil
            }

            rowStart += rowCount
            onProgress?(Double(rowStart) / Double(recoveryBlockCount))
        }

        // Read back results
        return Data(bytes: recoveryBuffer.contents(), count: recoverySize)
    }

    // MARK: - Metal Shader Source

    nonisolated private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    #define ROWS 8

    struct PAR2Uniforms {
        uint blockSize;
        uint blockCount;
        uint recoveryBlockCount;
        uint symbolsPerBlock;
    };

    // Each thread computes symbol `tid.x` of ROWS consecutive recovery blocks,
    // starting at row `rowBase + tid.y * ROWS`.
    //
    // For source word d in block b, the contribution to row r is
    //   antilog[(log(d) + log(base_b) * r) mod 65535]
    // log(d) is looked up once per word and reused for all ROWS rows, and the
    // coefficient log for row r+1 is the one for row r plus log(base_b), so the
    // only modulo is one 32-bit reduction per block. (The previous kernel did a
    // 64-bit modulo per block per thread, which dominated GPU time.)
    // Bounds: log(base) < 65535 and r < 65536, so log(base) * r fits in 32 bits.
    kernel void par2Generate(
        device const ushort* data          [[buffer(0)]],
        device ushort*       recovery      [[buffer(1)]],
        device const ushort* logTable      [[buffer(2)]],
        device const ushort* antilogTable  [[buffer(3)]],
        device const ushort* logBases      [[buffer(4)]],
        constant PAR2Uniforms& uniforms    [[buffer(5)]],
        constant uint& rowBase             [[buffer(6)]],
        uint2 tid                          [[thread_position_in_grid]]
    ) {
        uint symbolPos = tid.x;
        uint r0 = rowBase + tid.y * ROWS;   // PAR2 exponents are 0-based row indices
        if (symbolPos >= uniforms.symbolsPerBlock || r0 >= uniforms.recoveryBlockCount) return;

        ushort acc[ROWS];
        for (uint k = 0; k < ROWS; k++) acc[k] = 0;

        for (uint b = 0; b < uniforms.blockCount; b++) {
            ushort d = data[b * uniforms.symbolsPerBlock + symbolPos];
            if (d == 0) continue;               // 0 * coeff == 0
            uint logD = logTable[d];
            uint logBase = logBases[b];
            uint logCoeff = (logBase * r0) % 65535;
            for (uint k = 0; k < ROWS; k++) {
                uint s = logCoeff + logD;
                if (s >= 65535) s -= 65535;
                acc[k] ^= antilogTable[s];
                logCoeff += logBase;
                if (logCoeff >= 65535) logCoeff -= 65535;
            }
        }

        for (uint k = 0; k < ROWS; k++) {
            uint r = r0 + k;
            if (r < uniforms.recoveryBlockCount) {
                recovery[r * uniforms.symbolsPerBlock + symbolPos] = acc[k];
            }
        }
    }
    """
}
