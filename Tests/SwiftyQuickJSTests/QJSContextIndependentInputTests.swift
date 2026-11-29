import SwiftJavaScript
import Testing

@testable import SwiftyQuickJS

@Suite
struct QJSContextIndependentInputTests {
  @Test
  func classificationOverloadsWorkInContext() async {
    let virtualMachine = await QJSVirtualMachine(.nonblocking)
    let context = await QJSContext(virtualMachine: virtualMachine, .nonblocking)

    await context.withInstantContext { scope in
      let arrayResult = scope.makeArray()
      let array: QJSValue
      switch consume arrayResult {
      case .value(let value):
        array = value
      case .exception:
        preconditionFailure("makeArray failed")
      }
      let arrayIsArray = array.isArray()
      let arrayIsBuffer = array.isArrayBuffer()
      let arrayIsTyped = array.isTypedArray()

      let buffer = QJSArrayBuffer(byteLength: 8, in: scope)
      let bufferIsBuffer = buffer.withValue { $0.isArrayBuffer() }
      let bufferIsArray = buffer.withValue { $0.isArray() }

      let typedArray = QJSTypedArray(kind: .uint8Array, length: 4, in: scope)
      let typedIsTyped = typedArray.withValue { $0.isTypedArray() }
      let typedIsBuffer = typedArray.withValue { $0.isArrayBuffer() }

      let number = scope.makeNumber(1)
      let numberIsArray = number.isArray()
      let numberIsBuffer = number.isArrayBuffer()
      let numberIsTyped = number.isTypedArray()

      #expect(arrayIsArray)
      #expect(!arrayIsBuffer)
      #expect(!arrayIsTyped)
      #expect(bufferIsBuffer)
      #expect(!bufferIsArray)
      #expect(typedIsTyped)
      #expect(!typedIsBuffer)
      #expect(!numberIsArray)
      #expect(!numberIsBuffer)
      #expect(!numberIsTyped)
    }
  }

  @Test
  func propertyKeysWorkAcrossContextsOfTheSameRuntime() async {
    let virtualMachine = await QJSVirtualMachine(.nonblocking)
    let first = await QJSContext(virtualMachine: virtualMachine, .nonblocking)
    let second = await QJSContext(virtualMachine: virtualMachine, .nonblocking)

    let key = await first.withInstantContext { scope in
      scope.makePropertyStringKey("shared")
    }

    let value = await second.withInstantContext { scope -> Double in
      let objectResult = scope.makeObject()
      let object: QJSValue
      switch consume objectResult {
      case .value(let value):
        object = scope.persist(value)
      case .exception:
        return .nan
      }

      let number = scope.makeNumber(7)
      _ = object.setProperty(key, to: number, attributes: .none, in: scope)
      let readResult = object.getProperty(key, in: scope)
      switch consume readResult {
      case .value(let value):
        return value.toNumber()
      case .exception:
        return .nan
      }
    }
    #expect(value == 7)
  }

  @Test
  func preparedScriptsWorkAcrossVirtualMachines() async {
    let firstVirtualMachine = await QJSVirtualMachine(.nonblocking)
    let secondVirtualMachine = await QJSVirtualMachine(.nonblocking)
    var first: QJSContext? = await QJSContext(
      virtualMachine: firstVirtualMachine, .nonblocking)
    let second = await QJSContext(virtualMachine: secondVirtualMachine, .nonblocking)

    let prepared = await first!.withInstantContext { scope in
      scope.prepareScript("40 + 2")
    }
    let direct = QJSPreparedScript(source: "40 + 2")
    first = nil
    await firstVirtualMachine.gc()

    let results = await second.withInstantContext { scope -> (Double, Double) in
      let preparedResult = scope.evaluateScript(
        prepared,
        sourceURL: nil,
        startingLineNumber: 1
      )
      let directResult = scope.evaluateScript(
        direct,
        sourceURL: nil,
        startingLineNumber: 1
      )
      var preparedValue = Double.nan
      switch consume preparedResult {
      case .value(let value):
        preparedValue = value.toNumber()
      case .exception:
        break
      }
      var directValue = Double.nan
      switch consume directResult {
      case .value(let value):
        directValue = value.toNumber()
      case .exception:
        break
      }
      return (preparedValue, directValue)
    }
    #expect(results.0 == 42)
    #expect(results.1 == 42)
  }
}
