// 移植骨架：把这份文件当作“填空模板”。
//
// 用法（给 AI）：
//   1. 复制到 Sources/HarnessLightCore/，改名为 <你的型号>Protocol.swift
//   2. 按 docs/PORTING-KIT.md 第 4 节的顺序，实现每个 TODO
//   3. 每实现一项就跑一次第 6 节的验收命令
//
// 不要在这里写界面或状态逻辑——这一层只做“翻译”。

import Foundation

// MARK: - 1. 设备标识

public enum KeyboardIdentity {
    /// 换键盘：改成目标键盘的 VID
    public static let vendorIDs: [UInt16] = [0x0000]

    /// 换键盘：改成目标键盘的 PID（有线/无线可能各一个）
    public static let productIDs: Set<UInt16> = [0x0000]

    /// 换键盘：产品名里用来二次确认的关键字（防止同厂商鼠标被误认）
    public static let productNameHints: [String] = ["YOUR-MODEL"]

    /// 灯珠数量：影响应用侧动画的亮度台阶
    public static let ledCount = 12
}

// MARK: - 2. 报文格式
//
// 目标：把 LightBarState 变成若干条要发送的报文。
// 提示：写入顺序通常比报文内容更容易出错，务必实测。

public enum KeyboardProtocol {
    /// TODO: 是否需要 "开槽" 帧（本项目 QHW 的 512）
    public static func openSlot(state: LightBarState, sequence: UInt8) -> [UInt8]? {
        return nil
    }

    /// TODO: 写颜色/亮度/速度
    public static func writeParams(state: LightBarState, sequence: UInt8) -> [UInt8] {
        // 典型字段：enabled, brightness, speed, colorIndex, direction, r, g, b
        return []
    }

    /// TODO: 真正点亮（本项目 QHW 的 770）；很多协议缺这一帧就只存颜色不亮
    public static func enable(state: LightBarState, sequence: UInt8) -> [UInt8]? {
        return nil
    }

    /// TODO: 是否需要周期性“占用/握手”帧让驱动让出控制权
    public static func occupancy(sequence: UInt8) -> [UInt8]? {
        return nil
    }

    /// 把上面几帧拼成一次完整写入。顺序按你的实测结果调整。
    public static func reports(state: LightBarState, sequence: UInt8) -> [[UInt8]] {
        var frames: [[UInt8]] = []
        var seq = sequence
        if let open = openSlot(state: state, sequence: seq) { frames.append(open); seq = seq &+ 1 }
        frames.append(writeParams(state: state, sequence: seq)); seq = seq &+ 1
        if let enable = enable(state: state, sequence: seq) { frames.append(enable); seq = seq &+ 1 }
        return frames
    }
}

// MARK: - 3. 上行事件解析
//
// 目标：把设备发来的原始字节变成 KeyboardEvent。
// 先用 --vendor-dump 抓：按下侧键、滚一格、什么都不做，各是什么报文。

public enum KeyboardInput {
    /// TODO: 侧键事件。返回轮模式（没有就返回 0xFF = “无模式信息”）
    public static func sideKeyWheelMode(in bytes: [UInt8]) -> UInt8? {
        // 典型模式：检查 reportId / 命令号 / bitmap，再读模式字节
        return nil
    }

    /// TODO: 侧键的按钮式事件（按下/松开）
    public static func sideKeyPressed(in bytes: [UInt8]) -> Bool {
        return false
    }

    /// TODO: 滚轮增量。通常来自标准鼠标接口的 5 字节报文
    public static func wheelDelta(in bytes: [UInt8]) -> Int? {
        guard bytes.count >= 5 else { return nil }
        let delta = Int8(bitPattern: bytes[4])
        return delta == 0 ? nil : (delta > 0 ? 1 : -1)
    }

    /// TODO: 设备是否在回传“模式已变”（可用于识别按键 + 自愈滚轮模式）
    public static func modeReport(in bytes: [UInt8]) -> UInt8? {
        return nil
    }
}

// MARK: - 4. 适配层必须提供的两个方向
//
// 你不需要实现下面这些（已存在），但要让它们指向你的实现：
//
//   HIDController.vendorIDs / productIDs / isG87V3   → KeyboardIdentity
//   LightingController.reports(for:...)              → KeyboardProtocol.reports
//   KeyboardMonitor.handleVendor / handleWheelReport → KeyboardInput.*
//
// 完成后按 PORTING-KIT.md 第 9 节的检查表逐项验收。
