using System;
using System.Runtime.InteropServices;
using System.Threading;
using UnityEngine;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    /// <summary>
    /// Records one mobile (Android / OpenHarmony) GPU timestamp sample on the graphics queue.
    /// Complete and read each sample before submitting another one.
    /// </summary>
    public sealed class AstcGpuTimestamp
    {
        private const string Library = "astc-gpu-timestamp";
        private const int Disjoint = -3;
        private static int s_NextSample;

        private readonly IntPtr m_Callback;
        private readonly int m_EventBase;
        private readonly int m_SampleId = Interlocked.Increment(ref s_NextSample);
        internal bool MeasureCopyPhase { get; }
        private CommandBuffer m_Commands;
        private AstcGlesMipTailTransfer m_GlesTail;
        private bool m_CopyMarked;
        private bool m_Ended;

        public readonly struct Sample
        {
            public readonly double TotalMs;
            public readonly double EncodeMs;
            public readonly double CopyMs;
            public readonly bool HasCopySplit;

            internal Sample(double totalMs, double encodeMs, double copyMs, bool hasCopySplit)
            {
                TotalMs = totalMs;
                EncodeMs = encodeMs;
                CopyMs = copyMs;
                HasCopySplit = hasCopySplit;
            }
        }

        [DllImport(Library)] private static extern IntPtr AstcGpuTimestampGetCallback(out int eventBase);
        [DllImport(Library)] private static extern int AstcGpuTimestampRead(int sampleId, out double totalMs,
            out double encodeMs, out double copyMs);

        public AstcGpuTimestamp(bool measureCopyPhase = true)
        {
            GraphicsDeviceType api = SystemInfo.graphicsDeviceType;
            if (!AstcPlatform.IsMobileVulkanOrGlesPlatform || IntPtr.Size != 8 ||
                (api != GraphicsDeviceType.Vulkan && api != GraphicsDeviceType.OpenGLES3))
                throw new PlatformNotSupportedException("ASTC GPU timestamps require Android or OpenHarmony 64-bit Vulkan or OpenGL ES.");

            m_Callback = AstcGpuTimestampGetCallback(out m_EventBase);
            if (m_Callback == IntPtr.Zero)
                throw new InvalidOperationException("The ASTC timestamp plugin was not initialized by Unity.");
            MeasureCopyPhase = measureCopyPhase;
        }

        /// <summary>
        /// Records a single-mip 2D encode and copy into an existing ASTC destination.
        /// An optional structured buffer captures the final 16-byte blocks after the end timestamp.
        /// </summary>
        public void RecordEncode(CommandBuffer cmd, Texture2D source, Texture2D destination,
            BlockSize blockSize, CompressQuality quality, ComputeBuffer captureBlocks = null)
        {
            RecordEncode(cmd, source, destination, TextureType.Default, blockSize, quality, captureBlocks);
        }

        public void RecordEncode(CommandBuffer cmd, Texture2D source, Texture2D destination, TextureType textureType,
            BlockSize blockSize, CompressQuality quality, ComputeBuffer captureBlocks = null)
        {
            AstcGpuBackend.Encode(cmd, source, destination, textureType, blockSize, quality,
                0, 0, 0, 0, false, timestamp: this, captureBlocks: captureBlocks, callerOwnsCommand: true);
        }

#if ASTC_GPU_ACCEPTANCE
        public static void PumpNaturalProbeFences() => AstcGlesFenceTicket.Pump();

        internal void SetOwnedMipTail(AstcGlesMipTailTransfer tail) => m_GlesTail = tail;

        public bool CommandLocalHdrProbeRecorded { get; internal set; }

        public static void SetCommandLocalHdrProbeDisabled(bool disabled) =>
            AstcGpuBackend.DisableCommandLocalHdrForProbe = disabled;

        public static void SetNaturalThoroughProbeDisabled(bool disabled) =>
            AstcGpuBackend.DisableNaturalThoroughForProbe = disabled;

        public bool SubmitOwnedLdrFourBenchmark(CommandBuffer commands, Texture2D source, Texture2D destination,
            BlockSize blockSize, CompressQuality quality, ComputeBuffer captureBlocks, RenderTexture sampleTarget)
        {
            return AstcGpuBackend.SubmitOwnedLdrFourBenchmark(commands, source, destination,
                blockSize, quality, this, captureBlocks, sampleTarget);
        }

        public static bool SubmitOwnedHdrMipBenchmark(CommandBuffer commands, Texture2D source, Texture2D destination,
            BlockSize blockSize, CompressQuality quality, AstcGpuTimestamp timer, CommandBuffer completion)
        {
            return AstcGpuBackend.SubmitOwnedHdrMipBenchmark(commands, source, destination,
                blockSize, quality, timer, completion);
        }

        public bool SubmitOwnedLdrFourMipBenchmark(CommandBuffer commands, Texture2D source, Texture2D destination,
            BlockSize blockSize, CompressQuality quality, CommandBuffer completion)
        {
            return AstcGpuBackend.SubmitOwnedLdrFourMipBenchmark(commands, source, destination,
                blockSize, quality, this, completion);
        }

        public static bool SubmitOwnedHdrBenchmark(CommandBuffer commands, Texture2D source, Texture2D destination,
            BlockSize blockSize, CompressQuality quality, AstcGpuTimestamp timer, ComputeBuffer captureBlocks = null)
        {
            return AstcGpuBackend.SubmitOwnedHdrBenchmark(commands, source, destination,
                blockSize, quality, timer, captureBlocks);
        }
#endif

        /// <summary>
        /// Processes one compression queue tick on the Unity main thread. The sample covers the total GPU time
        /// for the direct texture encode and copy batch. Other jobs in the tick follow the normal queue schedule.
        /// </summary>
        /// <returns>Whether the queue submitted a timed direct batch for <see cref="TryRead"/>.</returns>
        public bool RecordQueueFrame(AstcCompressionQueue queue)
        {
            if (queue == null)
                throw new ArgumentNullException(nameof(queue));
            EnsureUnused();
            return queue.ProcessFrameWithTimestamp(this);
        }

        /// <summary>Records GPU mip generation, ASTC encoding and direct delivery of the complete chain.</summary>
        public void RecordGeneratedMipChain(CommandBuffer cmd, Texture2D source, Texture2D destination,
            TextureType textureType, BlockSize blockSize, CompressQuality quality)
        {
            RecordGeneratedMipChain(cmd, source, destination, textureType, blockSize, quality,
                allowGlesTail: false, out _);
        }

        /// <summary>Dispose the optional lifetime after submitting and completing the command buffer.</summary>
        public void RecordGeneratedMipChain(CommandBuffer cmd, Texture2D source, Texture2D destination,
            TextureType textureType, BlockSize blockSize, CompressQuality quality, out IDisposable lifetime)
        {
            RecordGeneratedMipChain(cmd, source, destination, textureType, blockSize, quality,
                allowGlesTail: true, out lifetime);
        }

        private void RecordGeneratedMipChain(CommandBuffer cmd, Texture2D source, Texture2D destination,
            TextureType textureType, BlockSize blockSize, CompressQuality quality, bool allowGlesTail, out IDisposable lifetime)
        {
            lifetime = null;
            if (destination == null)
                throw new ArgumentNullException(nameof(destination));
            if (!AstcGpuBackend.CanUseDirectCompress(source, textureType, blockSize, true, true,
                    out var format, out int mipCount, out bool generateMips, allowGlesTail) || !generateMips)
                throw new NotSupportedException("The source cannot generate a direct-copy ASTC mip chain.");
            if (destination.width != source.width || destination.height != source.height ||
                destination.mipmapCount != mipCount || destination.graphicsFormat != format)
                throw new ArgumentException("Destination does not match the generated ASTC mip chain.", nameof(destination));
            var glesTail = allowGlesTail ? AstcGpuBackend.CreateGlesTailTransfer(destination, blockSize) : null;
            try
            {
                RecordStart(cmd);
                AstcGpuBackend.RecordDirectCompressToTexture(cmd, source, destination, textureType, blockSize,
                    quality, mipCount, false, true, glesTail);
                RecordEnd(cmd);
                m_GlesTail = glesTail;
                lifetime = glesTail;
            }
            catch
            {
                glesTail?.CancelUnsubmitted();
                throw;
            }
        }

        public static bool TryRecordLdrStripForProbe(CommandBuffer command, Texture2D source,
            Texture2D destination, AstcCompressOptions options, int y, int height, ComputeBuffer capture)
        {
            if (AstcGpuBackend.TryGetLdrFourStrip(source, options, out var shader, out int kernel))
            {
                AstcGpuBackend.RecordLdrFourStrip(command, source, destination, options, shader, kernel, y, height, capture);
                return true;
            }
            return AstcGpuBackend.TryRecordHdrStripForProbe(command, source, destination, options, y, height, capture);
        }

        public void RecordEncodeRegion(CommandBuffer cmd, Texture source, Texture2D destination,
            TextureType textureType, BlockSize blockSize, CompressQuality quality, int destY,
            ComputeBuffer captureBlocks)
        {
            AstcGpuBackend.Encode(cmd, source, destination, textureType, blockSize, quality,
                0, 0, 0, destY, false, timestamp: this, captureBlocks: captureBlocks);
        }

        public void RecordStart(CommandBuffer cmd)
        {
            if (cmd == null)
                throw new ArgumentNullException(nameof(cmd));
            EnsureUnused();
            m_Commands = cmd;
            Record(0);
        }

        public void RecordBeforeCopy(CommandBuffer cmd)
        {
            CheckRecording(cmd);
            if (m_CopyMarked)
                throw new InvalidOperationException("The final copy timestamp was already recorded.");
            m_CopyMarked = true;
            Record(1);
        }

        public void RecordEnd(CommandBuffer cmd)
        {
            CheckRecording(cmd);
            Record(2);
            m_Ended = true;
        }

        /// <summary>
        /// Reads timestamps after GPU completion, for example after readback of the sampled ASTC destination.
        /// Returns false for a disjoint GLES sample so that the caller can retry it.
        /// </summary>
        public bool TryRead(out Sample sample)
        {
            if (!m_Ended)
                throw new InvalidOperationException("Record the end timestamp before reading the sample.");
            m_GlesTail?.VerifySubmitted();
            int status = AstcGpuTimestampRead(m_SampleId, out double total, out double encode, out double copy);
            sample = default;
            if (status == Disjoint)
                return false;
            if (status != 1 || !ValidTime(total) || total == 0 || !ValidTime(encode) || !ValidTime(copy))
                throw new InvalidOperationException($"ASTC GPU timestamp sample {m_SampleId} failed with status {status}.");
            sample = new Sample(total, encode, copy, m_CopyMarked);
            return true;
        }

        public bool TryPoll(out Sample sample, out bool disjoint)
        {
            if (!m_Ended)
                throw new InvalidOperationException("Record the end timestamp before polling the sample.");
            int status = AstcGpuTimestampRead(m_SampleId, out double total, out double encode, out double copy);
            sample = default;
            disjoint = status == Disjoint;
            // A sole outstanding sample can still be waiting for Start, End, or a Vulkan query result.
            if (status == -5 || status == 0 || status == -101)
                return false;
            if (disjoint)
                return true;
            if (status != 1 || !ValidTime(total) || total == 0 || !ValidTime(encode) || !ValidTime(copy))
                throw new InvalidOperationException($"ASTC GPU timestamp sample {m_SampleId} failed with status {status}.");
            sample = new Sample(total, encode, copy, m_CopyMarked);
            return true;
        }

        private static bool ValidTime(double time) => !double.IsNaN(time) && !double.IsInfinity(time) && time >= 0;

        private void EnsureUnused()
        {
            if (m_Commands != null)
                throw new InvalidOperationException("A GPU timestamp sample can be recorded only once.");
        }

        private void CheckRecording(CommandBuffer cmd)
        {
            if (cmd == null || !ReferenceEquals(m_Commands, cmd) || m_Ended)
                throw new InvalidOperationException("Record all timestamps for the sample in the same command buffer.");
        }

        private void Record(int offset) =>
            m_Commands.IssuePluginEventAndData(m_Callback, m_EventBase + offset, new IntPtr(m_SampleId));
    }
}
