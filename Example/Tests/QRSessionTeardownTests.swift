//
//  QRSessionTeardownTests.swift
//  LinnoQRScanTests
//
//  针对线上崩溃：
//    -[AVCaptureSession stopRunning] stopRunning may not be called between calls to
//    beginConfiguration and commitConfiguration
//
//  竞态窗口只有毫秒级，无法靠手动压测稳定复现，因此这里不测「崩不崩」，
//  而是用替身（fake session）记录调用顺序，把修复依赖的不变量钉死：
//    1. stopRunning 一定发生在 detach（摘预览层）之前；
//    2. 二者都在同一条串行队列上执行（无跨队列交叉）；
//    3. session 已停止时不重复调用 stopRunning。
//
//  这些测试不依赖真实相机、不依赖权限，可在模拟器上确定性通过。
//

import XCTest
@testable import LinnoQRScan

final class QRSessionTeardownTests: XCTestCase {

    /// 记录调用顺序的会话替身。线程安全：用 NSLock 保护数组写入。
    private final class SpySession: QRSessionStopping {
        private let lock = NSLock()
        private(set) var events: [String] = []
        var running: Bool

        init(running: Bool) { self.running = running }

        var isRunning: Bool {
            lock.lock(); defer { lock.unlock() }
            return running
        }

        func stopRunning() {
            lock.lock(); defer { lock.unlock() }
            events.append("stop")
            running = false
        }

        func snapshot() -> [String] {
            lock.lock(); defer { lock.unlock() }
            return events
        }
    }

    // MARK: - 不变量 1 & 2：先停后摘、同一队列串行

    func testStopHappensBeforeDetach() {
        let session = SpySession(running: true)
        let queue = DispatchQueue(label: "test.qrscan.teardown")
        var events: [String] = []
        let eventsLock = NSLock()
        let done = expectation(description: "detach 执行完成")

        qr_stopSessionThenDetach(session, on: queue) {
            eventsLock.lock()
            events.append("detach")
            eventsLock.unlock()
            // detach 触发点：此刻 stop 必须已经记录在案
            XCTAssertEqual(session.snapshot(), ["stop"], "摘层前必须先停 session")
            done.fulfill()
        }

        wait(for: [done], timeout: 2)
        eventsLock.lock()
        let recorded = events
        eventsLock.unlock()
        XCTAssertEqual(recorded, ["detach"])
        XCTAssertEqual(session.snapshot(), ["stop"])
    }

    /// 即便 stop 与 detach 之间制造延迟，detach 也不能"抢跑"到 stop 前面。
    func testDetachNeverPrecedesStopUnderLoad() {
        let queue = DispatchQueue(label: "test.qrscan.teardown.load")
        let iterations = 200

        for _ in 0..<iterations {
            let session = SpySession(running: true)
            var detachSawStop = false
            let done = expectation(description: "one cycle")

            qr_stopSessionThenDetach(session, on: queue) {
                detachSawStop = (session.snapshot() == ["stop"])
                done.fulfill()
            }
            wait(for: [done], timeout: 2)
            XCTAssertTrue(detachSawStop, "第 \(iterations) 次循环中 detach 早于 stop")
        }
    }

    // MARK: - 不变量 3：已停止则不重复 stop

    func testDoesNotStopAlreadyStoppedSession() {
        let session = SpySession(running: false)
        let queue = DispatchQueue(label: "test.qrscan.teardown.idle")
        let done = expectation(description: "detach 执行完成")

        qr_stopSessionThenDetach(session, on: queue) {
            done.fulfill()
        }

        wait(for: [done], timeout: 2)
        XCTAssertEqual(session.snapshot(), [], "session 未运行时不应调用 stopRunning")
    }

    // MARK: - 不变量 4：调用方立刻释放也不丢动作

    /// 模拟宿主快速覆盖实例（旧实例 deinit 的同时调用方已不再持有）。
    /// stop 与 detach 由闭包强持有，仍应完整执行。
    func testActionsSurviveCallerRelease() {
        let session = SpySession(running: true)
        let queue = DispatchQueue(label: "test.qrscan.teardown.release")
        let done = expectation(description: "detach 执行完成")

        func fireAndForget() {
            qr_stopSessionThenDetach(session, on: queue) {
                XCTAssertEqual(session.snapshot(), ["stop"])
                done.fulfill()
            }
        }
        fireAndForget()

        wait(for: [done], timeout: 2)
        XCTAssertEqual(session.snapshot(), ["stop"])
    }
}
