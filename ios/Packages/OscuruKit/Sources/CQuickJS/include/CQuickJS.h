#pragma once
#include "../QuickJS/quickjs.h"

// Swift cannot import compound literal macros or variadic error helpers.
static inline JSValue jsUndefined(void) { return JS_UNDEFINED; }
static inline JSValue jsInterrupted(JSContext *ctx) {
    return JS_ThrowInternalError(ctx, "interrupted");
}

// QuickJS's formatted errors truncate at 255 bytes. Keep the whole API diagnostic.
static inline JSValue jsFailure(JSContext *ctx, bool range, const char *message, size_t length) {
    JSValue error = range ? JS_NewRangeError(ctx, "%s", "") : JS_NewError(ctx);
    if (JS_IsException(error)) return error;
    JSValue text = JS_NewStringLen(ctx, message, length);
    if (JS_IsException(text) || JS_DefinePropertyValueStr(ctx, error, "message", text, JS_PROP_WRITABLE | JS_PROP_CONFIGURABLE) < 0) {
        JS_FreeValue(ctx, error);
        return JS_EXCEPTION;
    }
    return JS_Throw(ctx, error);
}
