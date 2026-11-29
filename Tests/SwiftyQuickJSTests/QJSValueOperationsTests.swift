import Testing

@testable import SwiftJavaScript
@testable import SwiftyQuickJS

#if canImport(CQuickJSStatic)
  import CQuickJSStatic
#elseif canImport(CQuickJSDynamic)
  import CQuickJSDynamic
#elseif canImport(CQuickJSSystem)
  import CQuickJSSystem
#endif

// MARK: - QJSValue property/object/invocation surface (S5)
//
// Mirror of `JSCValueOperationsTests` on the reference-counted engine. Every
// engine result is a new reference (+1); adopting it onto the scope arena is
// what the drain later settles exactly once, so the exception path must adopt
// too rather than drop the handle.

private func makeContext() -> (OpaquePointer, OpaquePointer) {
  let runtime = quickJSMakeRuntime()
  guard let context = JS_NewContext(runtime) else {
    preconditionFailure("QuickJS could not create a context")
  }
  return (runtime, context)
}

@_lifetime(borrow scope)
private func adoptObject(in scope: borrowing QJSInstantContext) -> QJSValue {
  let result = scope.makeObject()
  switch consume result {
  case .value(let value):
    return value
  case .exception:
    preconditionFailure("QuickJS object creation returned an exception")
  }
}

@_lifetime(borrow scope)
private func adoptEvaluated(
  _ source: String,
  in scope: borrowing QJSInstantContext
) -> QJSValue {
  let script = scope.prepareScript(source)
  let result = scope.evaluateScript(
    script,
    sourceURL: nil,
    startingLineNumber: 1
  )
  switch consume result {
  case .value(let value):
    return value
  case .exception:
    preconditionFailure("QuickJS evaluation of \(source) threw")
  }
}

@_lifetime(borrow scope)
private func adoptString(
  _ value: String,
  in scope: borrowing QJSInstantContext
) -> QJSValue {
  guard let created = quickJSMakeString(value, in: scope.contextRef) else {
    preconditionFailure("QuickJS could not create a string")
  }
  return scope.adoptCreated(created)
}

/// Collapse a noncopyable result into a Copyable description before any
/// assertion reads it.
private func describe(_ result: consuming JSResult<QJSValue>) -> String {
  switch consume result {
  case .value(let value):
    return value.toString()
  case .exception:
    return "<exception>"
  }
}

@_lifetime(copy result)
private func value(_ result: consuming JSResult<QJSValue>) -> QJSValue {
  switch consume result {
  case .value(let value):
    return value
  case .exception:
    preconditionFailure("expected a value result")
  }
}

private func isBoxedObject<V: SwiftJavaScript.JSValue & ~Copyable & ~Escapable>(
  _ value: borrowing V,
  in scope: borrowing V.InstantContext
) -> Bool {
  let result = value.toObject(in: scope)
  switch consume result {
  case .value(let object):
    return object.isObject()
  case .exception:
    return false
  }
}

// MARK: - `#isolation` callback (iso2 shape)

/// Isolated to the context actor, so `value.getProperty("name")` resolves to
/// the core same-name overload whose `in context` defaults to `#isolation`.
/// The window is opened on the actor itself, so nothing but the context handle
/// crosses isolation.
private func isolatedNameRead(
  _ contextRef: OpaquePointer,
  on _: isolated QJSContext
) -> String {
  let scope = QJSInstantContext(contextRef: contextRef)
  let object = adoptObject(in: scope)
  let text = adoptString("seven", in: scope)
  _ = object.setProperty("name", to: text, attributes: .none, in: scope)
  switch object.getProperty("name") {
  case .value(let result):
    return result.toString()
  case .exception:
    return "<exception>"
  }
}

@Suite
struct QJSValueOperationsTests {
  @Test
  func readsWritesAndRemovesStaticAndKeyProperties() {
    let (runtime, context) = makeContext()
    do {
      let scope = QJSInstantContext(contextRef: context)
      let object = adoptObject(in: scope)
      let text = adoptString("seven", in: scope)

      let didSet = object.setProperty("name", to: text, attributes: .none, in: scope)
      let hasName = object.hasProperty("name", in: scope)
      let hasAbsent = object.hasProperty("absent", in: scope)
      let readText = describe(object.getProperty("name", in: scope))
      let absentText = describe(object.getProperty("absent", in: scope))
      let names = object.propertyNames(in: scope)
      #expect(didSet)
      #expect(hasName)
      #expect(!hasAbsent)
      #expect(readText == "seven")
      #expect(absentText == "undefined")
      #expect(names == ["name"])

      guard let keyHandle = quickJSMakePropertyStringAtom("count", in: context) else {
        Issue.record("QuickJS could not make a property key")
        return
      }
      let number = scope.adoptCreated(quickJSMakeNumber(3, in: context)!)
      do {
        let key = QJSPropertyStringKey(
          atom: keyHandle,
          contextRef: context,
          context: nil
        )
        let keyDidSet = object.setProperty(
          key,
          to: number,
          attributes: .none,
          in: scope
        )
        let keyHas = object.hasProperty(key, in: scope)
        let keyRead = describe(object.getProperty(key, in: scope))
        let keyDeleted = object.deleteProperty(key, in: scope)
        let keyHasAfterDelete = object.hasProperty(key, in: scope)
        #expect(keyDidSet)
        #expect(keyHas)
        #expect(keyRead == "3")
        #expect(keyDeleted)
        #expect(!keyHasAfterDelete)
      }
      // Ownership of `keyHandle` moved into `key`; the wrapper releases it.

      let deleted = object.deleteProperty("name", in: scope)
      let hasAfterDelete = object.hasProperty("name", in: scope)
      #expect(deleted)
      #expect(!hasAfterDelete)
      #expect(object.propertyNames(in: scope).isEmpty)

      // Callback-window value views only carry an identity; the direct-value
      // surface accepts them by borrowing that identity.
      let callbackValue = QJSValue(
        value: text.value,
        contextRef: context
      )
      let callbackDidSet = object.setProperty(
        "alias",
        to: callbackValue,
        attributes: .none,
        in: scope
      )
      let aliasText = describe(object.getProperty("alias", in: scope))
      #expect(callbackDidSet)
      #expect(aliasText == "seven")

      #expect(scope.contextRef == context)
    }
    JS_FreeContext(context)
    JS_FreeRuntime(runtime)
  }

  @Test
  func callsConstructsInvokesMethodsAndClassifiesObjects() {
    let (runtime, context) = makeContext()
    do {
      let scope = QJSInstantContext(contextRef: context)
      let text = adoptString("seven", in: scope)

      let function = adoptEvaluated("(function () { return 42; })", in: scope)
      let callText = describe(function.call(arguments: Span(), in: scope))
      #expect(callText == "42")

      let thisFunction = adoptEvaluated("(function () { return this.name; })", in: scope)
      let receiver = adoptObject(in: scope)
      _ = receiver.setProperty("name", to: text, attributes: .none, in: scope)
      let thisText = describe(thisFunction.call(this: receiver, arguments: Span(), in: scope))
      #expect(thisText == "seven")

      let constructor = adoptEvaluated("(function () { this.value = 11; })", in: scope)
      let instance: QJSValue
      let constructResult = constructor.construct(arguments: Span(), in: scope)
      switch consume constructResult {
      case .value(let constructed):
        instance = constructed
      case .exception:
        preconditionFailure("expected a value result")
      }
      let instanceValue = describe(instance.getProperty("value", in: scope))
      #expect(instanceValue == "11")

      let methodObject = adoptEvaluated(
        "({ value: 21, double: function () { return this.value * 2; }, plus: function (n) { return this.value + n; } })",
        in: scope
      )
      let methodText = describe(methodObject.invokeMethod("double", arguments: Span(), in: scope))
      let argument = scope.adoptCreated(quickJSMakeNumber(21, in: context)!)
      let callArguments = UnsafeMutablePointer<QJSCallArgument>.allocate(capacity: 1)
      callArguments.initialize(to: argument.asCallArgument())
      defer {
        callArguments.deinitialize(count: 1)
        callArguments.deallocate()
      }
      let withArgumentText = describe(
        methodObject.invokeMethod(
          "plus",
          arguments: Span(_unsafeStart: callArguments, count: 1),
          in: scope
        )
      )
      #expect(methodText == "42")
      #expect(withArgumentText == "42")

      let array = adoptEvaluated("[1, 2, 3]", in: scope)
      let date = adoptEvaluated("new Date()", in: scope)
      let arrayBuffer = adoptEvaluated("new ArrayBuffer(8)", in: scope)
      let typedArray = adoptEvaluated("new Uint8Array(8)", in: scope)
      let arrayIsArray = array.isArray(in: scope)
      let methodIsArray = methodObject.isArray(in: scope)
      let dateIsDate = date.isDate(in: scope)
      let methodIsDate = methodObject.isDate(in: scope)
      let instanceOfConstructor = instance.isInstanceOf(constructor, in: scope)
      let instanceOfFunction = instance.isInstanceOf(function, in: scope)
      let bufferIsArrayBuffer = arrayBuffer.isArrayBuffer(in: scope)
      let typedIsTypedArray = typedArray.isTypedArray(in: scope)
      let typedIsArrayBuffer = typedArray.isArrayBuffer(in: scope)
      let arrayIsTypedArray = array.isTypedArray(in: scope)
      #expect(arrayIsArray)
      #expect(!methodIsArray)
      #expect(dateIsDate)
      #expect(!methodIsDate)
      #expect(instanceOfConstructor)
      #expect(!instanceOfFunction)
      #expect(bufferIsArrayBuffer)
      #expect(typedIsTypedArray)
      #expect(!typedIsArrayBuffer)
      #expect(!arrayIsTypedArray)

      let number = scope.adoptCreated(quickJSMakeNumber(7, in: context)!)
      let boxedIsObject = isBoxedObject(number, in: scope)
      #expect(boxedIsObject)

      let numberText = adoptString("7", in: scope)
      let loose = number.looselyEquals(numberText)
      let strict = number.strictlyEquals(numberText)
      let strictSame = number.strictlyEquals(number)
      #expect(loose)
      #expect(!strict)
      #expect(strictSame)

      // The callback-value parameter overloads borrow the same identities.
      let receiverShell = QJSValue(
        value: receiver.value,
        contextRef: context
      )
      let callbackThisText = describe(
        thisFunction.call(this: receiverShell, arguments: Span(), in: scope)
      )
      #expect(callbackThisText == "seven")

      let constructorShell = QJSValue(
        value: constructor.value,
        contextRef: context
      )
      let callbackInstanceOf = instance.isInstanceOf(constructorShell, in: scope)
      #expect(callbackInstanceOf)

      #expect(scope.contextRef == context)
    }
    JS_FreeContext(context)
    JS_FreeRuntime(runtime)
  }

  @Test
  func propertyExceptionAdoptsTheThrownValue() {
    let (runtime, context) = makeContext()
    do {
      let scope = QJSInstantContext(contextRef: context)
      let throwing = adoptEvaluated(
        "({ get boom() { throw new Error('kaboom'); } })",
        in: scope
      )

      let message: String
      switch throwing.getProperty("boom", in: scope) {
      case .value:
        Issue.record("expected a property exception")
        message = ""
      case .exception(let exception):
        message = exception.toString()
      }
      #expect(message.contains("kaboom"))
      // The exception value was adopted, so later reads in the same window
      // still work and the scope drains cleanly.
      let names = throwing.propertyNames(in: scope)
      #expect(names == ["boom"])
      #expect(scope.contextRef == context)
    }
    JS_FreeContext(context)
    JS_FreeRuntime(runtime)
  }

  @Test
  func readsPropertyThroughTheIsolationDefaultOverload() async {
    // The `in:` default reads `#isolation`, so the *opened window* and the
    // actor must be the same context: use the concrete context's own handle.
    let context = await QJSContext(.nonblocking)
    let isolatedText = await isolatedNameRead(context.contextRef, on: context)
    #expect(isolatedText == "seven")
  }
}
