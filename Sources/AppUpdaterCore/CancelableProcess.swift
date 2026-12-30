// 出自 tShot（https://github.com/gabinlin1990/tShot，Apache-2.0）的 Flows/UpdateController.swift（文件尾部），
// 抽取为通用 AppUpdater 包：解压 / 列清单用的可取消子进程。
import Foundation

/// 跑一个子进程并等它退出（不阻塞调用线程）；支持协作取消：取消时 terminate 子进程，`run()` 抛 `CancellationError`。
/// 可选收集标准输出（`capturesStandardOutput`）：`run()` 返回时输出已经收完，用 `standardOutputData` 读。
public final class CancelableProcess: @unchecked Sendable {
    private let process = Process()
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int32, Error>?
    private var cancelled = false
    private var finished = false
    private var terminated = false
    /// 收集标准输出时的管道（不收集 = nil）
    private let outputPipe: Pipe?
    /// 收集标准输出时的字节上限（nil = 不限制；超限时只保留到上限并终止子进程）
    private let maxOutputBytes: Int?
    private let outputLock = NSLock()
    private var outputData = Data()
    private var outputTruncated = false
    /// 收输出的后台读线程已经起来了（`run()` 失败时不会起，也就不用等它的信号量）
    private var drainingOutput = false
    /// 输出读到 EOF 的信号（子进程退出后管道才 EOF）
    private let outputDrained = DispatchSemaphore(value: 0)

    public init(executableURL: URL, arguments: [String], capturesStandardOutput: Bool = false,
                maxOutputBytes: Int? = nil) {
        process.executableURL = executableURL
        process.arguments = arguments
        if capturesStandardOutput {
            let pipe = Pipe()
            process.standardOutput = pipe
            outputPipe = pipe
            self.maxOutputBytes = maxOutputBytes
        } else {
            outputPipe = nil
            self.maxOutputBytes = nil
        }
    }

    /// 子进程的标准输出（只有 `capturesStandardOutput: true` 时才有内容；`run()` 返回后调用保证是完整的）
    public var standardOutputData: Data {
        outputLock.lock()
        defer { outputLock.unlock() }
        return outputData
    }

    /// 标准输出是否因超过 `maxOutputBytes` 被截断（调用方应把这次执行当作失败 / 拒绝）
    public var standardOutputTruncated: Bool {
        outputLock.lock()
        defer { outputLock.unlock() }
        return outputTruncated
    }

    /// 等进程退出；返回退出码。被取消 → 抛 `CancellationError`
    public func run() async throws -> Int32 {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                lock.unlock()
                process.terminationHandler = { [weak self] proc in
                    self?.resume(status: proc.terminationStatus)
                }
                startDrainingOutput()
                do {
                    try process.run()
                } catch {
                    resume(error: error)
                    return
                }
                // 启动前就被取消（cancel() 那一刻进程还没跑起来）：补一刀
                terminateIfCancelled()
            }
        } onCancel: {
            cancel()
        }
    }

    /// 另起一个后台线程把管道读到 EOF：边跑边收，子进程写满管道缓冲也不会卡住；
    /// 输出在 `resume` 之前收完，调用方拿到的清单是完整的。
    /// 设了 `maxOutputBytes` 时边读边限长：超限立即停止累加并终止子进程（防恶意 zip 清单撑爆内存）。
    private func startDrainingOutput() {
        guard let pipe = outputPipe else { return }
        outputLock.lock()
        if drainingOutput {
            outputLock.unlock()
            return
        }
        drainingOutput = true
        outputLock.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let handle = pipe.fileHandleForReading
            while true {
                let chunk: Data
                do {
                    guard let part = try handle.read(upToCount: 64 * 1024), !part.isEmpty else { break }
                    chunk = part
                } catch {
                    break
                }
                guard let self else { break }
                var overflow = false
                self.outputLock.lock()
                if let limit = self.maxOutputBytes, self.outputData.count + chunk.count > limit {
                    let remaining = max(0, limit - self.outputData.count)
                    if remaining > 0 {
                        self.outputData.append(chunk.prefix(remaining))
                    }
                    self.outputTruncated = true
                    overflow = true
                } else {
                    self.outputData.append(chunk)
                }
                self.outputLock.unlock()
                if overflow {
                    self.terminateForOutputOverflow()
                    break
                }
            }
            self?.outputDrained.signal()
        }
    }

    /// 输出超限：terminate 子进程（和取消走同一套安全终止，不碰 continuation）
    private func terminateForOutputOverflow() {
        lock.lock()
        let shouldTerminate = !finished && !terminated && process.isRunning
        if shouldTerminate { terminated = true }
        lock.unlock()
        if shouldTerminate { process.terminate() }
    }

    /// 等标准输出收干净：子进程退出后管道就 EOF 了；万一写端被别处还占着，最多等 1 秒，不无限卡住流程
    private func waitForOutputDrain() {
        outputLock.lock()
        let waiting = drainingOutput
        outputLock.unlock()
        guard waiting else { return }
        _ = outputDrained.wait(timeout: .now() + 1)
    }

    private func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        terminateIfCancelled()
    }

    private func terminateIfCancelled() {
        lock.lock()
        let shouldTerminate = cancelled && !finished && !terminated && process.isRunning
        if shouldTerminate { terminated = true }
        lock.unlock()
        if shouldTerminate { process.terminate() }
    }

    private func resume(status: Int32) {
        lock.lock()
        guard !finished, let continuation = continuation else {
            lock.unlock()
            return
        }
        finished = true
        self.continuation = nil
        let wasCancelled = cancelled
        lock.unlock()
        // 先等输出收完再回调调用方（否则 `standardOutputData` 可能是半截的）
        waitForOutputDrain()
        if wasCancelled {
            continuation.resume(throwing: CancellationError())
        } else {
            continuation.resume(returning: status)
        }
    }

    private func resume(error: Error) {
        lock.lock()
        guard !finished, let continuation = continuation else {
            lock.unlock()
            return
        }
        finished = true
        self.continuation = nil
        lock.unlock()
        // 进程没拉起来：把自己这端的写端关掉，让收输出的线程读到 EOF 退出（否则它会一直挂着）
        try? outputPipe?.fileHandleForWriting.close()
        continuation.resume(throwing: error)
    }
}
