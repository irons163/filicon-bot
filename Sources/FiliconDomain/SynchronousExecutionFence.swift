/// A host-owned lifecycle fence held through a synchronous side effect.
/// Implementations must fail closed when they cannot combine their authorities.
public protocol SynchronousExecutionFence: Sendable {
    func check() throws
    func commit<Value>(_ operation: () throws -> Value) throws -> Value
    func combining(_ other: any SynchronousExecutionFence) throws -> any SynchronousExecutionFence
}
