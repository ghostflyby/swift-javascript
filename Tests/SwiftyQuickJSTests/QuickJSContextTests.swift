import Synchronization
import Testing

@testable import SwiftJavaScript
@testable import SwiftyQuickJS

#if canImport(CQuickJSStatic)
  import CQuickJSStatic
  typealias CQuickJSValue = CQuickJSStatic.JSValue
  typealias CQuickJSValueUnion = CQuickJSStatic.JSValueUnion
#elseif canImport(CQuickJSDynamic)
  import CQuickJSDynamic
  typealias CQuickJSValue = CQuickJSDynamic.JSValue
  typealias CQuickJSValueUnion = CQuickJSDynamic.JSValueUnion
#endif

/// The S8 creation path: the surface VM creates the engine context on its VM
/// thread and the actor installs the context data box. The persistent-handle
/// coverage below also runs on the surface context.
@Test func quickJSSurfaceVirtualMachineCreatesContexts() async {
  let virtualMachine = await QJSVirtualMachine(.nonblocking)
  let context = await QJSContext(virtualMachine: virtualMachine, .nonblocking)

  #expect(context.virtualMachine == virtualMachine)
  #expect(context.contextDataStorageBox() != nil)

  let text = await context.withInstantContext { scope in
    scope.makeString("quickjs").toString()
  }
  #expect(text == "quickjs")

  await virtualMachine.gc()
}

@Test func quickJSValueHandleStoresHandleAndContextDirectly() async {
  let context = await QJSContext(
    virtualMachine: await QJSVirtualMachine(.nonblocking), .nonblocking)

  await context.withInstantContext { scope in
    let value = scope.makeNumber(42)
    let handle = value.value
    let stored = QJSValue(value: handle, contextRef: scope.contextRef)
    #expect(stored.value.tag == handle.tag)
    #expect(stored.value.u.int32 == handle.u.int32)
    #expect(stored.contextRef == scope.contextRef)
    // Both views are non-owning; the arena created by makeNumber owns the
    // reference and settles it at drain.
  }
}

@Test func quickJSHandleStorageWordsLayout() {
  #expect(MemoryLayout<CQuickJSValue>.stride == 2 * MemoryLayout<UInt64>.stride)
  #expect(MemoryLayout<CQuickJSValueUnion>.size == MemoryLayout<UInt64>.size)
}

/// Stage 3 §2.3: `persist` is a creation-reference **transfer**, not a
/// retain-and-abandon. QuickJS is reference-counted, so the accounting is
/// observable through the runtime allocator: while the context default scope
/// holds the value the runtime has one more live allocation than the baseline,
/// and after the context drains the runtime returns exactly to baseline.
/// A leaked creation reference (the old +1) would keep the string and its
/// allocation alive here; a double settlement would corrupt/free it twice.
@Test func quickJSPersistTransferSettlesCreationReferenceExactlyOnce() async {
  let virtualMachine = await QJSVirtualMachine(.nonblocking)
  var context: QJSContext? = await QJSContext(virtualMachine: virtualMachine, .nonblocking)
  let runtime = OpaquePointer(bitPattern: await virtualMachine.runtimeBits())!

  var baseline = JSMemoryUsage()
  JS_ComputeMemoryUsage(runtime, &baseline)

  await context!.withInstantContext { scope in
    let created = scope.makeString("stage3-persist-transfer")
    let transferred = scope.persist(created)

    #expect(quickJSValueIdentityEquals(transferred.value, created.value))
    #expect(transferred.toString() == "stage3-persist-transfer")
  }

  // The source arena is gone. Because persist removed the element, its drain
  // released nothing: the value is still exactly one live allocation in the
  // context default scope.
  var whileDefaultScopeHolds = JSMemoryUsage()
  JS_ComputeMemoryUsage(runtime, &whileDefaultScopeHolds)
  #expect(whileDefaultScopeHolds.malloc_count == baseline.malloc_count + 1)
  #expect(whileDefaultScopeHolds.malloc_size > baseline.malloc_size)

  // The context default scope drains with the context.
  context = nil
  await awaitQuickJSSettlement(on: virtualMachine)

  // The single creation reference was settled by the default-scope drain.
  // Zero leak (the old retain-and-abandon left +1) and zero double free (the
  // source had nothing left to settle).
  var afterDrain = JSMemoryUsage()
  JS_ComputeMemoryUsage(runtime, &afterDrain)
  #expect(afterDrain.malloc_count == baseline.malloc_count)
  #expect(afterDrain.malloc_size == baseline.malloc_size)
}

/// FIFO sentinel for the persistent-handle settlement path (same shape as
/// the Mock tests' `IsolatedDeinitBarrier`, `JSEngineCoreTypesTests.swift`):
/// the stateful ping forces a real isolation hop onto the VM's dedicated
/// executor, so the await returns only after cleanup closures queued before
/// it have run. The counter is load-bearing — an empty actor method is
/// optimized into a non-hopping call.
private actor QuickJSSettlementBarrier {
  nonisolated let unownedExecutor: UnownedSerialExecutor
  private var pings = 0

  init(virtualMachine: QJSVirtualMachine) {
    self.unownedExecutor = virtualMachine.unownedExecutor
  }

  func ping() {
    pings &+= 1
  }

  func pingCount() -> Int { pings }
}

private func awaitQuickJSSettlement(on virtualMachine: QJSVirtualMachine) async {
  let barrier = QuickJSSettlementBarrier(virtualMachine: virtualMachine)
  await barrier.ping()
  _ = await barrier.pingCount()
}

/// Stage 4 design §8.2 case 4: a full mint/invalidate cycle returns the
/// runtime allocator to its baseline (`JS_ComputeMemoryUsage` as the proxy,
/// the Stage 3 §2.3 ledger convention). Every binding duplicates a
/// reference to a distinct engine-allocated string, so a never-settled or
/// double-settled binding is observable as a permanent allocator delta.
///
/// The first cycle is warmup: it pays one-time costs (lazy runtime
/// structures, registry slab) whose slots the measured cycle then reuses.
/// "No growth" is the exact equality of the measured cycle — the leak
/// detector is per-cycle growth, not first-touch allocation.
@Test func quickJSPersistentHandleCycleReturnsAllocatorToBaseline() async {
  let virtualMachine = await QJSVirtualMachine(.nonblocking)
  var context: QJSContext? = await QJSContext(virtualMachine: virtualMachine, .nonblocking)
  let runtime = OpaquePointer(bitPattern: await virtualMachine.runtimeBits())!
  let bindings = 1000

  func mintCycle() async -> [QJSPersistentHandle] {
    await context!.withInstantContext { scope in
      var handles: [QJSPersistentHandle] = []
      handles.reserveCapacity(bindings)
      for index in 0..<bindings {
        let value = scope.makeString("stage4-baseline-\(index)")
        handles.append(scope.makePersistentHandle(value))
      }
      return handles
    }
  }

  // Warmup cycle: settles back onto the free list, so the measured cycle
  // reuses its slots instead of growing the slab.
  let warmupHandles = await mintCycle()
  for handle in warmupHandles {
    #expect(handle.invalidate())
  }
  await awaitQuickJSSettlement(on: virtualMachine)

  var baseline = JSMemoryUsage()
  JS_ComputeMemoryUsage(runtime, &baseline)

  // Measured cycle: 1000 engine-allocated strings kept alive only by their
  // bindings, then all invalidated and settled through the VM executor.
  let measuredHandles = await mintCycle()
  for handle in measuredHandles {
    #expect(handle.invalidate())
  }
  await awaitQuickJSSettlement(on: virtualMachine)

  var after = JSMemoryUsage()
  JS_ComputeMemoryUsage(runtime, &after)
  #expect(after.malloc_count == baseline.malloc_count)
  #expect(after.malloc_size == baseline.malloc_size)

  context = nil
}

private func makeQuickJSClassContext() -> (OpaquePointer, OpaquePointer) {
  let runtime = quickJSMakeRuntime()
  guard let context = JS_NewContext(runtime) else {
    preconditionFailure("QuickJS could not create a context handle")
  }
  return (runtime, context)
}

private final class QuickJSExportedNode: JSClassValueConvertible, @unchecked Sendable {
  typealias Context = QJSContext
  typealias ParentClass = JSClassParentDescriptor<QJSContext, Never>
  typealias PropertyNameAccumulator = Never
  typealias ClassDefinition = QJSClassDefinition

  var name: String
  var count: Double

  init(name: String, count: Double) {
    self.name = name
    self.count = count
  }

  static var jsClassDefinition: QJSClassDefinition {
    var definition = QJSClassDefinition()
    definition.className = "QuickJSExportedNode"
    definition.hasProperty = { _, _, property in
      property == "name" || property == "count" || property == "label"
    }
    definition.getProperty = { context, this, property in
      guard let instance = try? Self.tryDecode(context.value(from: this), in: context) else {
        return context.throw(
          QJSValue(
            string: "failed to decode QuickJSExportedNode",
            in: context
          )
        )
      }
      switch property {
      case "name":
        return context.return(QJSValue(string: instance.name, in: context))
      case "count":
        return context.return(QJSValue(number: instance.count, in: context))
      case "label":
        return context.return(
          context.makeFunction(named: "label") { c, this, arguments in
            let thisValue = QJSValue(
              value: this.value, contextRef: c.contextRef
            )
            guard
              let instance = try? QuickJSExportedNode.tryDecode(thisValue, in: c),
              arguments.count == 1
            else {
              return c.returnUndefined()
            }
            let prefix = arguments.withValue(at: 0, in: c) { value in
              value.toString()
            }
            return c.return(c.persist(c.makeString("\(prefix):\(instance.name):\(instance.count)")))
          }
        )
      default:
        return context.returnUndefined()
      }
    }
    definition.setProperty = { context, this, property, value in
      guard let instance = try? Self.tryDecode(context.value(from: this), in: context) else {
        return context.throw(
          QJSValue(
            string: "failed to decode QuickJSExportedNode",
            in: context
          )
        )
      }
      switch property {
      case "name":
        instance.name = context.value(from: value).toString()
      case "count":
        instance.count = context.value(from: value).toNumber()
      default:
        return nil
      }
      return nil
    }
    definition.deleteProperty = { _, _, property in
      property == "name" || property == "count"
    }
    return definition
  }
}

private final class QuickJSStaticMemberNode: JSClassValueConvertible, @unchecked Sendable {
  typealias Context = QJSContext
  typealias ParentClass = JSClassParentDescriptor<QJSContext, Never>
  typealias PropertyNameAccumulator = Never
  typealias ClassDefinition = QJSClassDefinition

  var count: Double

  init(count: Double) {
    self.count = count
  }

  static var jsClassDefinition: QJSClassDefinition {
    var definition = QJSClassDefinition()
    definition.className = "QuickJSStaticMemberNode"
    definition.staticValues = [
      JSStaticValue(
        name: "count",
        attributes: .dontDelete,
        getProperty: { context, this in
          guard let instance = try? Self.tryDecode(context.value(from: this), in: context) else {
            return context.throw(
              QJSValue(string: "failed to decode node", in: context)
            )
          }
          return context.return(QJSValue(number: instance.count, in: context))
        },
        setProperty: { context, this, value in
          guard let instance = try? Self.tryDecode(context.value(from: this), in: context) else {
            return context.throw(
              QJSValue(string: "failed to decode node", in: context)
            )
          }
          instance.count = context.value(from: value).toNumber()
          return nil
        }
      )
    ]
    definition.staticFunctions = [
      JSStaticFunction(name: "describe", attributes: .none) { context, this, arguments in
        guard let instance = try? Self.tryDecode(context.value(from: this), in: context),
          arguments.count == 1
        else {
          return context.returnUndefined()
        }
        return arguments.withValue(at: 0, in: context) { prefix in
          context.return(
            QJSValue(
              string: "\(prefix.toString()):\(instance.count)",
              in: context
            )
          )
        }
      }
    ]
    return definition
  }
}

private let quickJSLifecycleEvents = Mutex<[String]>([])

private final class QuickJSLifecycleNode: JSClassValueConvertible, @unchecked Sendable {
  typealias Context = QJSContext
  typealias ParentClass = JSClassParentDescriptor<QJSContext, Never>
  typealias PropertyNameAccumulator = Never
  typealias ClassDefinition = QJSClassDefinition

  static var jsClassDefinition: QJSClassDefinition {
    var definition = QJSClassDefinition()
    definition.className = "QuickJSLifecycleNode"
    definition.initialize = { _, _ in
      quickJSLifecycleEvents.withLock {
        $0.append("initialize")
      }
    }
    definition.finalize = { _ in
      quickJSLifecycleEvents.withLock {
        $0.append("finalize")
      }
    }
    return definition
  }
}

private final class QuickJSRuntimeParentNode: JSClassValueConvertible, @unchecked Sendable {
  typealias Context = QJSContext
  typealias ParentClass = JSClassParentDescriptor<QJSContext, Never>
  typealias PropertyNameAccumulator = Never
  typealias ClassDefinition = QJSClassDefinition

  static var jsClassDefinition: QJSClassDefinition {
    var definition = QJSClassDefinition()
    definition.className = "QuickJSRuntimeParentNode"
    return definition
  }
}

private final class QuickJSRuntimeChildNode: JSClassValueConvertible, @unchecked Sendable {
  typealias Context = QJSContext
  typealias ParentClass = JSClassParentDescriptor<QJSContext, Never>
  typealias PropertyNameAccumulator = Never
  typealias ClassDefinition = QJSClassDefinition

  static var jsClassDefinition: QJSClassDefinition {
    var definition = QJSClassDefinition()
    definition.className = "QuickJSRuntimeChildNode"
    definition.parentClass = .for(QuickJSRuntimeParentNode.self)
    return definition
  }
}

@Test func quickJSClassValueConvertibleRoundTripsReferenceIdentity() throws {
  let (runtime, contextHandle) = makeQuickJSClassContext()
  _ = runtime
  let context = QJSInstantContext(contextRef: contextHandle)

  let instance = QuickJSExportedNode(name: "leaf", count: 4)
  let encoded = try QuickJSExportedNode.tryEncode(instance, in: context)
  let decoded = try QuickJSExportedNode.tryDecode(encoded, in: context)

  #expect(decoded === instance)
}

@Test func quickJSClassValueConvertibleCachesClassesPerRuntime() throws {
  let (firstRuntime, firstHandle) = makeQuickJSClassContext()
  let (secondRuntime, secondHandle) = makeQuickJSClassContext()
  _ = firstRuntime
  _ = secondRuntime

  do {
    let context = QJSInstantContext(contextRef: firstHandle)
    let instance = QuickJSExportedNode(name: "first", count: 1)
    let encoded = try QuickJSExportedNode.tryEncode(instance, in: context)
    context.setGlobalProperty(encoded, forKey: "node")
    _ = context.evaluateScript("node.name = 'updated'")
    let decoded = try QuickJSExportedNode.tryDecode(encoded, in: context)

    #expect(decoded === instance)
    #expect(instance.name == "updated")
    switch encoded.getProperty("count", in: context) {
    case .value(let value):
      #expect(value.toNumber() == 1)
    case .exception:
      Issue.record("Expected class-backed property read to succeed")
    }
  }

  do {
    let context = QJSInstantContext(contextRef: secondHandle)
    let instance = QuickJSExportedNode(name: "second", count: 2)
    let encoded = try QuickJSExportedNode.tryEncode(instance, in: context)
    context.setGlobalProperty(encoded, forKey: "node")
    _ = context.evaluateScript("node.count = 3")
    let decoded = try QuickJSExportedNode.tryDecode(encoded, in: context)

    #expect(decoded === instance)
    #expect(instance.count == 3)
    switch encoded.getProperty("name", in: context) {
    case .value(let value):
      #expect(value.toString() == "second")
    case .exception:
      Issue.record("Expected class-backed property read to succeed")
    }
  }
}

@Test func quickJSRuntimeAwareParentLookupUsesSameRuntime() throws {
  let (firstRuntime, firstHandle) = makeQuickJSClassContext()
  let (secondRuntime, secondHandle) = makeQuickJSClassContext()
  _ = firstRuntime
  _ = secondRuntime

  do {
    let context = QJSInstantContext(contextRef: firstHandle)
    let childDefinition = QuickJSRuntimeChildNode.jsClassDefinition
    #expect(childDefinition.parentClass == .for(QuickJSRuntimeParentNode.self))

    do {
      let encoded = try QuickJSRuntimeChildNode.tryEncode(
        QuickJSRuntimeChildNode(), in: context)
      let privateData = context.hostObjectPrivateData(of: encoded)
      let storage = privateData.map {
        Unmanaged<JSClassAutoObjectStorage<QJSClassDefinition>>
          .fromOpaque($0)
          .takeUnretainedValue()
      }
      #expect(storage?.finalizeDepth == 2)
    } catch {
      Issue.record("Expected QuickJS child instance to encode with parent definition lookup")
    }

    do {
      let parent = try QuickJSRuntimeParentNode.tryEncode(
        QuickJSRuntimeParentNode(), in: context)
      let child = try QuickJSRuntimeChildNode.tryEncode(
        QuickJSRuntimeChildNode(), in: context)
      context.setGlobalProperty(parent, forKey: "parentNode")
      context.setGlobalProperty(child, forKey: "childNode")
      let prototypeResult = context.evaluateScript(
        "Object.getPrototypeOf(Object.getPrototypeOf(childNode)) === Object.getPrototypeOf(parentNode)"
      )
      switch consume prototypeResult {
      case .value(let value):
        let matchesPrototypeChain = value.toBoolean()
        #expect(matchesPrototypeChain)
      case .exception:
        Issue.record("Expected QuickJS child class prototype to materialize parent in same runtime")
      }
    } catch {
      Issue.record("Expected QuickJS parent and child classes to encode in the same runtime")
    }
  }

  do {
    let context = QJSInstantContext(contextRef: secondHandle)
    guard quickJSRuntimeRef(for: context.contextRef) != nil else {
      Issue.record("Expected QuickJS runtime handle")
      return
    }
    let childDefinition = QuickJSRuntimeChildNode.jsClassDefinition
    #expect(childDefinition.parentClass == .for(QuickJSRuntimeParentNode.self))
  }
}

@Test func quickJSClassBackedObjectSupportsDynamicPropertiesAndMethods() throws {
  let (runtime, contextHandle) = makeQuickJSClassContext()
  _ = runtime
  let context = QJSInstantContext(contextRef: contextHandle)

  let instance = QuickJSExportedNode(name: "leaf", count: 4)
  let node = try QuickJSExportedNode.tryEncode(instance, in: context)
  context.setGlobalProperty(node, forKey: "node")

  let readResult = context.evaluateScript("node.name + ':' + String(node.count)")
  switch consume readResult {
  case .value(let value):
    #expect(value.toString() == "leaf:4")
  case .exception:
    Issue.record("Expected QuickJS class-backed properties to be readable")
  }

  let writeResult = context.evaluateScript(
    "node.name = 'branch'; node.count = 9; node.label('id')")
  switch consume writeResult {
  case .value(let value):
    #expect(value.toString() == "id:branch:9.0")
  case .exception:
    Issue.record("Expected QuickJS class-backed properties and methods to work")
  }

  #expect(instance.name == "branch")
  #expect(instance.count == 9)

  let expandoResult = context.evaluateScript(
    "node.extra = 11; var before = node.extra + ':' + ('extra' in node); "
      + "delete node.extra; before + ':' + ('extra' in node)")
  switch consume expandoResult {
  case .value(let value):
    #expect(value.toString() == "11:true:false")
  case .exception:
    Issue.record("Expected dynamic QuickJS class-backed objects to support expando properties")
  }
}

@Test func quickJSClassBackedObjectSupportsStaticMembers() throws {
  let (runtime, contextHandle) = makeQuickJSClassContext()
  _ = runtime
  let context = QJSInstantContext(contextRef: contextHandle)

  let instance = QuickJSStaticMemberNode(count: 3)
  let node = try QuickJSStaticMemberNode.tryEncode(instance, in: context)
  context.setGlobalProperty(node, forKey: "node")

  let result = context.evaluateScript("node.count = 7; node.describe('value')")
  switch consume result {
  case .value(let value):
    #expect(value.toString() == "value:7.0")
  case .exception(let value):
    Issue.record("Expected QuickJS static class members to be visible: \(value.toString())")
  }

  #expect(instance.count == 7)

  let attributesResult = context.evaluateScript(
    "var deleteCount = delete node.count; "
      + "var countStillPresent = 'count' in node; "
      + "var deleteDescribe = delete node.describe; "
      + "[deleteCount, countStillPresent, deleteDescribe, 'describe' in node].join(':')")
  switch consume attributesResult {
  case .value(let value):
    #expect(value.toString() == "false:true:true:false")
  case .exception:
    Issue.record("Expected QuickJS static member attributes to be enforced")
  }

  let expandoResult = context.evaluateScript(
    "node.extra = 11; var before = node.extra + ':' + ('extra' in node); "
      + "delete node.extra; before + ':' + ('extra' in node)")
  switch consume expandoResult {
  case .value(let value):
    #expect(value.toString() == "11:true:false")
  case .exception:
    Issue.record("Expected QuickJS class-backed objects to support expando properties")
  }

  let undefinedExpandoResult = context.evaluateScript(
    "node.extra = undefined; 'extra' in node")
  switch consume undefinedExpandoResult {
  case .value(let value):
    let hasExtra = value.toBoolean()
    #expect(hasExtra)
  case .exception:
    Issue.record("Expected QuickJS has_property to see undefined-valued own properties")
  }
}

@Test func quickJSClassBackedObjectRunsLifecycleCallbacks() throws {
  quickJSLifecycleEvents.withLock {
    $0.removeAll()
  }
  let (runtime, contextHandle) = makeQuickJSClassContext()

  do {
    let context = QJSInstantContext(contextRef: contextHandle)
    let node = try QuickJSLifecycleNode.tryEncode(QuickJSLifecycleNode(), in: context)
    context.setGlobalProperty(node, forKey: "node")
    #expect(
      quickJSLifecycleEvents.withLock {
        $0 == ["initialize"]
      })
    _ = context.evaluateScript("node = null")
  }
  JS_RunGC(runtime)

  #expect(
    quickJSLifecycleEvents.withLock {
      $0 == ["initialize", "finalize"]
    })
}
