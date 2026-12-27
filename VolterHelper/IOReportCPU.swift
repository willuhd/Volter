//
//  IOReportCPU.swift
//  VolterHelper
//
//  Reads CPU cluster DOWN residency from IOReport. Device-tree `state` can
//  stay `waiting` while a cluster is actually in DOWN, so FixedFreq writes
//  must be gated on this counter.
//

import Foundation
import CoreFoundation
import Darwin

@_silgen_name("IOReportCopyChannelsInGroup")
nonisolated private func _IOReportCopyChannelsInGroup(
    _ group: CFString,
    _ subgroup: CFString?,
    _ agg: UInt64,
    _ err: UnsafeMutablePointer<Unmanaged<CFError>?>?,
    _ r2: UInt64
) -> Unmanaged<CFMutableDictionary>?

@_silgen_name("IOReportCreateSubscription")
nonisolated private func _IOReportCreateSubscription(
    _ r0: UnsafeMutableRawPointer?,
    _ desired: CFMutableDictionary,
    _ subbed: UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>?,
    _ cid: UInt64,
    _ err: UnsafeMutablePointer<Unmanaged<CFError>?>?
) -> Unmanaged<AnyObject>?

@_silgen_name("IOReportCreateSamples")
nonisolated private func _IOReportCreateSamples(
    _ sub: AnyObject,
    _ subbed: CFMutableDictionary,
    _ err: UnsafeMutablePointer<Unmanaged<CFError>?>?
) -> Unmanaged<CFDictionary>?

@_silgen_name("IOReportCreateSamplesDelta")
nonisolated private func _IOReportCreateSamplesDelta(
    _ prev: CFDictionary,
    _ cur: CFDictionary,
    _ err: UnsafeMutablePointer<Unmanaged<CFError>?>?
) -> Unmanaged<CFDictionary>?

@_silgen_name("IOReportIterate")
nonisolated private func _IOReportIterate(
    _ samples: CFDictionary,
    _ block: @convention(block) (CFDictionary) -> Int32
) -> Int32

@_silgen_name("IOReportChannelGetChannelName")
nonisolated private func _IOReportChannelGetChannelName(_ sample: CFDictionary) -> Unmanaged<CFString>?

@_silgen_name("IOReportStateGetCount")
nonisolated private func _IOReportStateGetCount(_ sample: CFDictionary) -> Int32

@_silgen_name("IOReportStateGetNameForIndex")
nonisolated private func _IOReportStateGetNameForIndex(_ sample: CFDictionary, _ index: Int32) -> Unmanaged<CFString>?

@_silgen_name("IOReportStateGetResidency")
nonisolated private func _IOReportStateGetResidency(_ sample: CFDictionary, _ index: Int32) -> Int64

enum IOReportCPU {
    /// Returns the DOWN residency delta for each CPU complex channel over the
    /// most recent 50 ms window, after a 50 ms warm-up sample. A positive value
    /// means the cluster spent time in DOWN during the window.
    nonisolated static func downResidencies() -> [String: Int64]? {
        guard let channels = _IOReportCopyChannelsInGroup(
            "CPU Stats" as CFString,
            "CPU Complex Performance States" as CFString,
            0,
            nil,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        var subbed: Unmanaged<CFMutableDictionary>?
        guard let sub = _IOReportCreateSubscription(nil, channels, &subbed, 0, nil)?.takeRetainedValue(),
              let subbedValue = subbed?.takeRetainedValue() else {
            return nil
        }
        guard let first = _IOReportCreateSamples(sub, subbedValue, nil)?.takeRetainedValue() else {
            return nil
        }
        usleep(50_000)
        guard let second = _IOReportCreateSamples(sub, subbedValue, nil)?.takeRetainedValue() else {
            return nil
        }
        usleep(50_000)
        guard let third = _IOReportCreateSamples(sub, subbedValue, nil)?.takeRetainedValue() else {
            return nil
        }
        _ = first
        guard let delta = _IOReportCreateSamplesDelta(second, third, nil)?.takeRetainedValue() else {
            return nil
        }
        var result: [String: Int64] = [:]
        _ = _IOReportIterate(delta) { sample in
            guard let name = _IOReportChannelGetChannelName(sample)?.takeUnretainedValue() as String? else {
                return 0
            }
            let count = _IOReportStateGetCount(sample)
            for index in 0..<count {
                guard let stateName = _IOReportStateGetNameForIndex(sample, index)?.takeUnretainedValue() as String? else {
                    continue
                }
                if stateName == "DOWN" {
                    result[name] = _IOReportStateGetResidency(sample, index)
                    break
                }
            }
            return 0
        }
        return result
    }

    /// Returns true when the cluster spent any time in DOWN during the sample
    /// window, false when it stayed out of DOWN, and nil when IOReport cannot
    /// be read.
    nonisolated static func isDomainDown(_ domain: String) -> Bool? {
        guard let down = downResidencies() else { return nil }
        guard let residency = down[domain] else { return nil }
        return residency > 0
    }
}
