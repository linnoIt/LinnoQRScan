//
//  QRTeardown.swift
//  QRScan
//
//  AVCaptureSession 拆解编排：把「停 session」与「摘预览层」收敛到同一条串行队列，
//  并固定顺序为「先停、后摘」，杜绝 stopRunning 撞进 AVFoundation 的隐式配置事务。
//
//  背景（线上崩溃）：
//    -[AVCaptureSession stopRunning] stopRunning may not be called between calls to
//    beginConfiguration and commitConfiguration
//  摘预览层会让 AVFoundation 重排 session 的连接图（隐式配置事务）。旧实现把摘层丢主线程、
//  stopRunning 丢 sessionQueue，两条队列互不等待 → stop 可能插进配置事务中间 → 异常崩溃。
//
//  抽成独立类型的目的：让「先停后摘」这条不变量可以被单元测试确定性验证，
//  而竞态本身在真机上只有毫秒级窗口、无法靠手动压测稳定复现。
//  本类型仅库内使用，不属于 public API，对宿主工程零影响。
//

import Foundation
import AVFoundation

/// 拆解步骤的最小抽象，便于测试注入替身记录调用顺序。
internal protocol QRSessionStopping {
    var isRunning: Bool { get }
    func stopRunning()
}

/// AVCaptureSession 天然满足该协议。
extension AVCaptureSession: QRSessionStopping {}

/// 把 AVCaptureSession 的停止编排到一条串行队列。
///
/// - Parameters:
///   - session: 遵循 `QRSessionStopping` 的会话（生产环境为 AVCaptureSession）。
///   - queue: 串行队列；所有 stop 调用都在此队列上执行。
///   - detach: 停完 session 后要执行的 UI 收尾（摘层、移除按钮），由调用方投递到主线程。
///
/// - Note: 该方法保证：调用返回后，stop 一定在 queue 上先执行，detach 后才被触发；
///         即便调用方立刻释放对象，闭包也已强持有 session 与 detach，动作不会丢失。
internal func qr_stopSessionThenDetach(
    _ session: QRSessionStopping,
    on queue: DispatchQueue,
    detach: @escaping () -> Void
) {
    queue.async {
        if session.isRunning {
            session.stopRunning()
        }
        // stop 完成后才做 UI 收尾。detach 由调用方负责切主线程，
        // 这里只保证「触发顺序」——配置事务与 stopRunning 不再跨队列交叉。
        detach()
    }
}
