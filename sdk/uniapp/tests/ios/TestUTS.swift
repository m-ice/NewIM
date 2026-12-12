import Foundation

// These types let the native simulator probe link the compiler-generated entry.
@objc public final class UTSCallback: NSObject {
    public func callAsFunction(_ values: String...) {}
}
