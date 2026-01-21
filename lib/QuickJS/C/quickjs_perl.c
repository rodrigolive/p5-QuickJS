/*
 * quickjs_perl.c - QuickJS to Duktape-compatible API wrapper for Perl
 *
 * This file provides a Duktape-compatible stack-based API on top of QuickJS
 * to enable drop-in replacement for JavaScript::Duktape.
 */

#define NO_XSLOCKS
#define PERL_NO_GET_CONTEXT

#include "EXTERN.h"
#include "perl.h"
#include "XSUB.h"
#include "ppport.h"
#include <time.h>
#include <stdlib.h>
#include <string.h>

#include "lib/quickjs/quickjs.h"
#include "lib/quickjs/quickjs-libc.h"

#ifndef Newx
#  define Newx(v,n,t) New(0,v,n,t)
#endif

/* Value stack implementation to emulate Duktape's stack-based API */
#define MAX_STACK_SIZE 1024

typedef struct {
    JSValue *values;
    int top;
    int capacity;
} ValueStack;

typedef struct {
    int timeout;
    size_t max_memory;
    size_t total_allocated;
    JSRuntime *rt;
    JSContext *ctx;
    ValueStack stack;
    clock_t start_time;
    SV **perl_callbacks;
    int callback_count;
    int callback_capacity;
} perlQJS;

/* Forward declarations */
static void fatal_handler(const char *msg);
static void stack_init(ValueStack *stack);
static void stack_free(perlQJS *qjs);
static int stack_push(perlQJS *qjs, JSValue val);
static JSValue stack_pop(perlQJS *qjs);
static JSValue stack_get(perlQJS *qjs, int idx);
static void stack_set(perlQJS *qjs, int idx, JSValue val);
static int normalize_index(perlQJS *qjs, int idx);

/* Type constants (Duktape-compatible) */
#define DUK_TYPE_NONE      0
#define DUK_TYPE_UNDEFINED 1
#define DUK_TYPE_NULL      2
#define DUK_TYPE_BOOLEAN   3
#define DUK_TYPE_NUMBER    4
#define DUK_TYPE_STRING    5
#define DUK_TYPE_OBJECT    6
#define DUK_TYPE_BUFFER    7
#define DUK_TYPE_POINTER   8
#define DUK_TYPE_LIGHTFUNC 9

/* Stack initialization */
static void stack_init(ValueStack *stack) {
    stack->capacity = 64;
    stack->values = (JSValue *)malloc(sizeof(JSValue) * stack->capacity);
    stack->top = 0;
}

/* Stack cleanup */
static void stack_free(perlQJS *qjs) {
    if (qjs->stack.values) {
        for (int i = 0; i < qjs->stack.top; i++) {
            JS_FreeValue(qjs->ctx, qjs->stack.values[i]);
        }
        free(qjs->stack.values);
        qjs->stack.values = NULL;
    }
}

/* Push value onto stack */
static int stack_push(perlQJS *qjs, JSValue val) {
    if (qjs->stack.top >= qjs->stack.capacity) {
        qjs->stack.capacity *= 2;
        qjs->stack.values = (JSValue *)realloc(qjs->stack.values,
            sizeof(JSValue) * qjs->stack.capacity);
    }
    qjs->stack.values[qjs->stack.top++] = val;
    return qjs->stack.top - 1;
}

/* Pop value from stack */
static JSValue stack_pop(perlQJS *qjs) {
    if (qjs->stack.top <= 0) {
        return JS_UNDEFINED;
    }
    return qjs->stack.values[--qjs->stack.top];
}

/* Normalize index (handle negative indices) */
static int normalize_index(perlQJS *qjs, int idx) {
    if (idx < 0) {
        return qjs->stack.top + idx;
    }
    return idx;
}

/* Get value at index */
static JSValue stack_get(perlQJS *qjs, int idx) {
    idx = normalize_index(qjs, idx);
    if (idx < 0 || idx >= qjs->stack.top) {
        return JS_UNDEFINED;
    }
    return qjs->stack.values[idx];
}

/* Set value at index */
static void stack_set(perlQJS *qjs, int idx, JSValue val) {
    idx = normalize_index(qjs, idx);
    if (idx >= 0 && idx < qjs->stack.top) {
        JS_FreeValue(qjs->ctx, qjs->stack.values[idx]);
        qjs->stack.values[idx] = val;
    }
}

/* Fatal error handler */
static void fatal_handler(const char *msg) {
    croak("%s", msg);
}

/* Timeout check callback */
static int check_timeout(void *opaque) {
    perlQJS *qjs = (perlQJS *)opaque;
    if (qjs->timeout > 0) {
        clock_t current = clock();
        int elapsed = (int)((current - qjs->start_time) / CLOCKS_PER_SEC);
        if (elapsed > qjs->timeout) {
            return 1;
        }
    }
    return 0;
}

/* Memory allocation functions for sandboxing */
static void *qjs_sandbox_malloc(JSMallocState *s, size_t size) {
    perlQJS *qjs = (perlQJS *)s->opaque;
    if (qjs->max_memory > 0) {
        if (qjs->total_allocated + size > qjs->max_memory) {
            return NULL;
        }
    }
    void *ptr = malloc(size);
    if (ptr) {
        qjs->total_allocated += size;
    }
    return ptr;
}

static void qjs_sandbox_free(JSMallocState *s, void *ptr) {
    if (ptr) {
        /* Note: we can't accurately track deallocation without storing sizes */
        free(ptr);
    }
}

static void *qjs_sandbox_realloc(JSMallocState *s, void *ptr, size_t size) {
    perlQJS *qjs = (perlQJS *)s->opaque;
    if (qjs->max_memory > 0 && size > 0) {
        if (qjs->total_allocated + size > qjs->max_memory) {
            return NULL;
        }
    }
    void *new_ptr = realloc(ptr, size);
    if (new_ptr && size > 0) {
        qjs->total_allocated += size; /* Approximate */
    }
    return new_ptr;
}

static size_t qjs_sandbox_malloc_usable_size(const void *ptr) {
    return 0; /* Not implemented */
}

/* Perl callback wrapper */
typedef struct {
    perlQJS *qjs;
    SV *callback;
} PerlCallbackData;

static JSValue perl_callback_wrapper(JSContext *ctx, JSValueConst this_val,
                                      int argc, JSValueConst *argv, int magic,
                                      JSValue *func_data) {
    PerlCallbackData *data = (PerlCallbackData *)JS_VALUE_GET_PTR(func_data[0]);
    perlQJS *qjs = data->qjs;
    SV *callback = data->callback;

    dTHX;
    dSP;

    /* Push arguments to Perl stack via our value stack */
    for (int i = 0; i < argc; i++) {
        stack_push(qjs, JS_DupValue(ctx, argv[i]));
    }

    /* Call the Perl callback */
    ENTER;
    SAVETMPS;
    PUSHMARK(SP);
    PUTBACK;

    int count = call_sv(callback, G_SCALAR | G_EVAL);

    SPAGAIN;

    JSValue result = JS_UNDEFINED;
    if (SvTRUE(ERRSV)) {
        STRLEN len;
        const char *err = SvPV(ERRSV, len);
        result = JS_ThrowTypeError(ctx, "%s", err);
    } else if (count > 0) {
        SV *ret = POPs;
        /* Convert return value - simplified for now */
        if (SvIOK(ret)) {
            result = JS_NewInt32(ctx, SvIV(ret));
        } else if (SvNOK(ret)) {
            result = JS_NewFloat64(ctx, SvNV(ret));
        } else if (SvPOK(ret)) {
            STRLEN len;
            const char *str = SvPV(ret, len);
            result = JS_NewStringLen(ctx, str, len);
        }
    }

    PUTBACK;
    FREETMPS;
    LEAVE;

    /* Pop our pushed arguments */
    for (int i = 0; i < argc; i++) {
        JS_FreeValue(ctx, stack_pop(qjs));
    }

    return result;
}

/* Create new context */
SV *perl_duk_new(const char *classname, size_t max_memory, int timeout) {
    dTHX;

    perlQJS *qjs = (perlQJS *)malloc(sizeof(perlQJS));
    memset(qjs, 0, sizeof(perlQJS));

    qjs->timeout = timeout;
    qjs->max_memory = max_memory;
    qjs->total_allocated = 0;
    qjs->start_time = clock();

    /* Create QuickJS runtime and context */
    qjs->rt = JS_NewRuntime();
    if (!qjs->rt) {
        free(qjs);
        croak("Failed to create QuickJS runtime");
    }

    if (max_memory > 0) {
        JS_SetMemoryLimit(qjs->rt, max_memory);
    }

    qjs->ctx = JS_NewContext(qjs->rt);
    if (!qjs->ctx) {
        JS_FreeRuntime(qjs->rt);
        free(qjs);
        croak("Failed to create QuickJS context");
    }

    /* Set runtime opaque data for timeout checking */
    JS_SetRuntimeOpaque(qjs->rt, qjs);

    /* Initialize the value stack */
    stack_init(&qjs->stack);

    /* Initialize callback storage */
    qjs->callback_capacity = 16;
    qjs->callback_count = 0;
    qjs->perl_callbacks = (SV **)malloc(sizeof(SV *) * qjs->callback_capacity);

    /* Add standard helpers (console.log, print, alert) */
    js_std_add_helpers(qjs->ctx, 0, NULL);

    /* Create blessed reference */
    SV *obj = newSViv((IV)qjs);
    SV *obj_ref = newRV_noinc(obj);
    sv_bless(obj_ref, gv_stashpv(classname, GV_ADD));
    SvREADONLY_on(obj);

    return obj_ref;
}

/* Get perlQJS from SV */
static perlQJS *get_qjs(SV *sv) {
    return (perlQJS *)SvIV(SvRV(sv));
}

/* Get type at stack index */
int perl_get_type(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    int tag = JS_VALUE_GET_TAG(val);

    if (JS_IsUndefined(val)) return DUK_TYPE_UNDEFINED;
    if (JS_IsNull(val)) return DUK_TYPE_NULL;
    if (JS_IsBool(val)) return DUK_TYPE_BOOLEAN;
    if (JS_IsNumber(val)) return DUK_TYPE_NUMBER;
    if (JS_IsString(val)) return DUK_TYPE_STRING;
    if (JS_IsObject(val)) return DUK_TYPE_OBJECT;

    return DUK_TYPE_NONE;
}

/* Push undefined */
void perl_push_undefined(perlQJS *qjs) {
    stack_push(qjs, JS_UNDEFINED);
}

/* Push null */
void perl_push_null(perlQJS *qjs) {
    stack_push(qjs, JS_NULL);
}

/* Push boolean true */
void perl_push_true(perlQJS *qjs) {
    stack_push(qjs, JS_TRUE);
}

/* Push boolean false */
void perl_push_false(perlQJS *qjs) {
    stack_push(qjs, JS_FALSE);
}

/* Push number */
void perl_push_number(perlQJS *qjs, double num) {
    stack_push(qjs, JS_NewFloat64(qjs->ctx, num));
}

/* Push int */
void perl_push_int(perlQJS *qjs, int num) {
    stack_push(qjs, JS_NewInt32(qjs->ctx, num));
}

/* Push string */
void perl_push_string(perlQJS *qjs, const char *str) {
    stack_push(qjs, JS_NewString(qjs->ctx, str));
}

/* Push string with length */
void perl_push_lstring(perlQJS *qjs, const char *str, size_t len) {
    stack_push(qjs, JS_NewStringLen(qjs->ctx, str, len));
}

/* Push object */
int perl_push_object(perlQJS *qjs) {
    return stack_push(qjs, JS_NewObject(qjs->ctx));
}

/* Push array */
int perl_push_array(perlQJS *qjs) {
    return stack_push(qjs, JS_NewArray(qjs->ctx));
}

/* Pop from stack */
void perl_pop(perlQJS *qjs) {
    JSValue val = stack_pop(qjs);
    JS_FreeValue(qjs->ctx, val);
}

/* Pop n values */
void perl_pop_n(perlQJS *qjs, int n) {
    for (int i = 0; i < n; i++) {
        perl_pop(qjs);
    }
}

/* Pop 2 values */
void perl_pop_2(perlQJS *qjs) {
    perl_pop_n(qjs, 2);
}

/* Get stack top */
int perl_get_top(perlQJS *qjs) {
    return qjs->stack.top;
}

/* Get string */
const char *perl_get_string(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    return JS_ToCString(qjs->ctx, val);
}

/* Get number */
double perl_get_number(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    double result;
    JS_ToFloat64(qjs->ctx, &result, val);
    return result;
}

/* Get int */
int perl_get_int(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    int32_t result;
    JS_ToInt32(qjs->ctx, &result, val);
    return result;
}

/* Get boolean */
int perl_get_boolean(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    return JS_ToBool(qjs->ctx, val);
}

/* Check if function */
int perl_is_function(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    return JS_IsFunction(qjs->ctx, val);
}

/* Check if array */
int perl_is_array(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    return JS_IsArray(qjs->ctx, val);
}

/* Check if object */
int perl_is_object(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    return JS_IsObject(val);
}

/* Check if string */
int perl_is_string(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    return JS_IsString(val);
}

/* Check if number */
int perl_is_number(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    return JS_IsNumber(val);
}

/* Duplicate value at index */
void perl_dup(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    stack_push(qjs, JS_DupValue(qjs->ctx, val));
}

/* Get property by string */
int perl_get_prop_string(perlQJS *qjs, int idx, const char *key) {
    JSValue obj = stack_get(qjs, idx);
    JSValue val = JS_GetPropertyStr(qjs->ctx, obj, key);
    stack_push(qjs, val);
    return !JS_IsUndefined(val);
}

/* Put property by string */
int perl_put_prop_string(perlQJS *qjs, int idx, const char *key) {
    idx = normalize_index(qjs, idx);
    JSValue obj = stack_get(qjs, idx);
    JSValue val = stack_pop(qjs);
    JS_SetPropertyStr(qjs->ctx, obj, key, val);
    return 1;
}

/* Put property */
int perl_put_prop(perlQJS *qjs, int idx) {
    idx = normalize_index(qjs, idx);
    JSValue val = stack_pop(qjs);
    JSValue key = stack_pop(qjs);
    JSValue obj = stack_get(qjs, idx);

    if (JS_IsString(key)) {
        const char *key_str = JS_ToCString(qjs->ctx, key);
        JS_SetPropertyStr(qjs->ctx, obj, key_str, val);
        JS_FreeCString(qjs->ctx, key_str);
    } else if (JS_IsNumber(key)) {
        int32_t key_idx;
        JS_ToInt32(qjs->ctx, &key_idx, key);
        JS_SetPropertyUint32(qjs->ctx, obj, key_idx, val);
    }
    JS_FreeValue(qjs->ctx, key);
    return 1;
}

/* Put property by index */
int perl_put_prop_index(perlQJS *qjs, int obj_idx, int arr_idx) {
    obj_idx = normalize_index(qjs, obj_idx);
    JSValue obj = stack_get(qjs, obj_idx);
    JSValue val = stack_pop(qjs);
    JS_SetPropertyUint32(qjs->ctx, obj, arr_idx, val);
    return 1;
}

/* Get property by index */
int perl_get_prop_index(perlQJS *qjs, int obj_idx, int arr_idx) {
    obj_idx = normalize_index(qjs, obj_idx);
    JSValue obj = stack_get(qjs, obj_idx);
    JSValue val = JS_GetPropertyUint32(qjs->ctx, obj, arr_idx);
    stack_push(qjs, val);
    return !JS_IsUndefined(val);
}

/* Delete property */
int perl_del_prop(perlQJS *qjs, int idx) {
    idx = normalize_index(qjs, idx);
    JSValue key = stack_pop(qjs);
    JSValue obj = stack_get(qjs, idx);

    JSAtom atom;
    if (JS_IsString(key)) {
        const char *key_str = JS_ToCString(qjs->ctx, key);
        atom = JS_NewAtom(qjs->ctx, key_str);
        JS_FreeCString(qjs->ctx, key_str);
    } else if (JS_IsNumber(key)) {
        int32_t key_idx;
        JS_ToInt32(qjs->ctx, &key_idx, key);
        atom = JS_NewAtomUInt32(qjs->ctx, key_idx);
    } else {
        JS_FreeValue(qjs->ctx, key);
        return 0;
    }

    JS_DeleteProperty(qjs->ctx, obj, atom, 0);
    JS_FreeAtom(qjs->ctx, atom);
    JS_FreeValue(qjs->ctx, key);
    return 1;
}

/* Eval string */
int perl_eval_string(perlQJS *qjs, const char *code) {
    qjs->start_time = clock();
    JSValue result = JS_Eval(qjs->ctx, code, strlen(code), "<eval>",
                             JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(result)) {
        JSValue exc = JS_GetException(qjs->ctx);
        stack_push(qjs, exc);
        return 1; /* Error */
    }
    stack_push(qjs, result);
    return 0; /* Success */
}

/* Protected eval string */
int perl_peval_string(perlQJS *qjs, const char *code) {
    return perl_eval_string(qjs, code);
}

/* Eval (uses top of stack as code) */
int perl_eval(perlQJS *qjs) {
    JSValue code_val = stack_pop(qjs);
    const char *code = JS_ToCString(qjs->ctx, code_val);
    int ret = perl_eval_string(qjs, code);
    JS_FreeCString(qjs->ctx, code);
    JS_FreeValue(qjs->ctx, code_val);
    return ret;
}

/* Protected eval */
int perl_peval(perlQJS *qjs) {
    return perl_eval(qjs);
}

/* Call function */
int perl_call(perlQJS *qjs, int nargs) {
    JSValue *args = NULL;
    if (nargs > 0) {
        args = (JSValue *)malloc(sizeof(JSValue) * nargs);
        for (int i = nargs - 1; i >= 0; i--) {
            args[i] = stack_pop(qjs);
        }
    }

    JSValue func = stack_pop(qjs);
    qjs->start_time = clock();
    JSValue result = JS_Call(qjs->ctx, func, JS_UNDEFINED, nargs, args);

    for (int i = 0; i < nargs; i++) {
        JS_FreeValue(qjs->ctx, args[i]);
    }
    free(args);
    JS_FreeValue(qjs->ctx, func);

    if (JS_IsException(result)) {
        JSValue exc = JS_GetException(qjs->ctx);
        stack_push(qjs, exc);
        return 1;
    }
    stack_push(qjs, result);
    return 0;
}

/* Protected call */
int perl_pcall(perlQJS *qjs, int nargs) {
    return perl_call(qjs, nargs);
}

/* Call method */
int perl_call_method(perlQJS *qjs, int nargs) {
    JSValue *args = NULL;
    if (nargs > 0) {
        args = (JSValue *)malloc(sizeof(JSValue) * nargs);
        for (int i = nargs - 1; i >= 0; i--) {
            args[i] = stack_pop(qjs);
        }
    }

    JSValue this_val = stack_pop(qjs);
    JSValue func = stack_pop(qjs);

    qjs->start_time = clock();
    JSValue result = JS_Call(qjs->ctx, func, this_val, nargs, args);

    for (int i = 0; i < nargs; i++) {
        JS_FreeValue(qjs->ctx, args[i]);
    }
    free(args);
    JS_FreeValue(qjs->ctx, func);
    JS_FreeValue(qjs->ctx, this_val);

    if (JS_IsException(result)) {
        JSValue exc = JS_GetException(qjs->ctx);
        stack_push(qjs, exc);
        return 1;
    }
    stack_push(qjs, result);
    return 0;
}

/* Protected call method */
int perl_pcall_method(perlQJS *qjs, int nargs) {
    return perl_call_method(qjs, nargs);
}

/* New (constructor call) */
int perl_new(perlQJS *qjs, int nargs) {
    JSValue *args = NULL;
    if (nargs > 0) {
        args = (JSValue *)malloc(sizeof(JSValue) * nargs);
        for (int i = nargs - 1; i >= 0; i--) {
            args[i] = stack_pop(qjs);
        }
    }

    JSValue constructor = stack_pop(qjs);
    qjs->start_time = clock();
    JSValue result = JS_CallConstructor(qjs->ctx, constructor, nargs, args);

    for (int i = 0; i < nargs; i++) {
        JS_FreeValue(qjs->ctx, args[i]);
    }
    free(args);
    JS_FreeValue(qjs->ctx, constructor);

    if (JS_IsException(result)) {
        JSValue exc = JS_GetException(qjs->ctx);
        stack_push(qjs, exc);
        return 1;
    }
    stack_push(qjs, result);
    return 0;
}

/* Protected new */
int perl_pnew(perlQJS *qjs, int nargs) {
    return perl_new(qjs, nargs);
}

/* Push global object */
void perl_push_global_object(perlQJS *qjs) {
    stack_push(qjs, JS_GetGlobalObject(qjs->ctx));
}

/* Push global stash */
void perl_push_global_stash(perlQJS *qjs) {
    JSValue global = JS_GetGlobalObject(qjs->ctx);
    JSValue stash = JS_GetPropertyStr(qjs->ctx, global, "__perl_stash__");
    if (JS_IsUndefined(stash)) {
        stash = JS_NewObject(qjs->ctx);
        JS_SetPropertyStr(qjs->ctx, global, "__perl_stash__", JS_DupValue(qjs->ctx, stash));
    }
    JS_FreeValue(qjs->ctx, global);
    stack_push(qjs, stash);
}

/* Get global string */
int perl_get_global_string(perlQJS *qjs, const char *key) {
    JSValue global = JS_GetGlobalObject(qjs->ctx);
    JSValue val = JS_GetPropertyStr(qjs->ctx, global, key);
    JS_FreeValue(qjs->ctx, global);
    stack_push(qjs, val);
    return !JS_IsUndefined(val);
}

/* Put global string */
int perl_put_global_string(perlQJS *qjs, const char *key) {
    JSValue val = stack_pop(qjs);
    JSValue global = JS_GetGlobalObject(qjs->ctx);
    JS_SetPropertyStr(qjs->ctx, global, key, val);
    JS_FreeValue(qjs->ctx, global);
    return 1;
}

/* Safe to string */
const char *perl_safe_to_string(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    return JS_ToCString(qjs->ctx, val);
}

/* Get heap pointer (for object tracking) */
void *perl_get_heapptr(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    if (!JS_IsObject(val)) return NULL;
    return JS_VALUE_GET_PTR(val);
}

/* Push heap pointer */
void perl_push_heapptr(perlQJS *qjs, void *ptr) {
    if (!ptr) {
        stack_push(qjs, JS_UNDEFINED);
        return;
    }
    /* Search for the object in our context - this is a simplified approach */
    /* In practice, we'd need to maintain a mapping */
    JSValue val = JS_MKPTR(JS_TAG_OBJECT, ptr);
    stack_push(qjs, JS_DupValue(qjs->ctx, val));
}

/* Require heap pointer */
void *perl_require_heapptr(perlQJS *qjs, int idx) {
    return perl_get_heapptr(qjs, idx);
}

/* Push this */
void perl_push_this(perlQJS *qjs) {
    /* In QuickJS, we use undefined for global this */
    stack_push(qjs, JS_UNDEFINED);
}

/* Enum object properties */
void perl_enum(perlQJS *qjs, int idx, int flags) {
    JSValue obj = stack_get(qjs, idx);
    JSPropertyEnum *props;
    uint32_t prop_count;

    int qjs_flags = JS_GPN_STRING_MASK;
    if (flags & (1 << 4)) { /* DUK_ENUM_OWN_PROPERTIES_ONLY */
        /* Default behavior in QuickJS */
    }
    if (flags & (1 << 0)) { /* DUK_ENUM_INCLUDE_NONENUMERABLE */
        qjs_flags |= JS_GPN_ENUM_ONLY;
    }

    JS_GetOwnPropertyNames(qjs->ctx, &props, &prop_count, obj, qjs_flags);

    /* Create an enumerator object to track state */
    JSValue enum_obj = JS_NewObject(qjs->ctx);
    JS_SetPropertyStr(qjs->ctx, enum_obj, "__props__",
        JS_NewInt32(qjs->ctx, (int32_t)(intptr_t)props));
    JS_SetPropertyStr(qjs->ctx, enum_obj, "__count__",
        JS_NewInt32(qjs->ctx, prop_count));
    JS_SetPropertyStr(qjs->ctx, enum_obj, "__index__",
        JS_NewInt32(qjs->ctx, 0));
    JS_SetPropertyStr(qjs->ctx, enum_obj, "__obj__",
        JS_DupValue(qjs->ctx, obj));

    stack_push(qjs, enum_obj);
}

/* Get next property in enumeration */
int perl_next(perlQJS *qjs, int enum_idx, int get_value) {
    JSValue enum_obj = stack_get(qjs, enum_idx);

    int32_t index, count;
    JSValue idx_val = JS_GetPropertyStr(qjs->ctx, enum_obj, "__index__");
    JSValue cnt_val = JS_GetPropertyStr(qjs->ctx, enum_obj, "__count__");
    JS_ToInt32(qjs->ctx, &index, idx_val);
    JS_ToInt32(qjs->ctx, &count, cnt_val);
    JS_FreeValue(qjs->ctx, idx_val);
    JS_FreeValue(qjs->ctx, cnt_val);

    if (index >= count) {
        return 0;
    }

    JSValue props_val = JS_GetPropertyStr(qjs->ctx, enum_obj, "__props__");
    int32_t props_ptr;
    JS_ToInt32(qjs->ctx, &props_ptr, props_val);
    JS_FreeValue(qjs->ctx, props_val);
    JSPropertyEnum *props = (JSPropertyEnum *)(intptr_t)props_ptr;

    JSAtom atom = props[index].atom;
    JSValue key = JS_AtomToString(qjs->ctx, atom);
    stack_push(qjs, key);

    if (get_value) {
        JSValue obj = JS_GetPropertyStr(qjs->ctx, enum_obj, "__obj__");
        JSValue val = JS_GetProperty(qjs->ctx, obj, atom);
        stack_push(qjs, val);
        JS_FreeValue(qjs->ctx, obj);
    }

    /* Increment index */
    JS_SetPropertyStr(qjs->ctx, enum_obj, "__index__",
        JS_NewInt32(qjs->ctx, index + 1));

    return 1;
}

/* Set finalizer */
void perl_set_finalizer(perlQJS *qjs, int idx) {
    /* QuickJS doesn't have the same finalizer API as Duktape */
    /* This is a no-op for now */
}

/* Buffer support */
void *perl_push_fixed_buffer(perlQJS *qjs, size_t size) {
    /* QuickJS uses ArrayBuffer instead of Duktape's buffer type */
    JSValue buf = JS_NewArrayBufferCopy(qjs->ctx, NULL, size);
    stack_push(qjs, buf);

    size_t buf_size;
    return JS_GetArrayBuffer(qjs->ctx, &buf_size, buf);
}

void *perl_get_buffer_data(perlQJS *qjs, int idx, size_t *out_size) {
    JSValue val = stack_get(qjs, idx);

    /* Try ArrayBuffer first */
    size_t size;
    uint8_t *ptr = JS_GetArrayBuffer(qjs->ctx, &size, val);
    if (ptr) {
        if (out_size) *out_size = size;
        return ptr;
    }

    /* Could be a TypedArray */
    size_t offset, length;
    ptr = JS_GetArrayBuffer(qjs->ctx, &size, val);
    if (ptr) {
        if (out_size) *out_size = size;
        return ptr;
    }

    if (out_size) *out_size = 0;
    return NULL;
}

/* Push pointer */
void perl_push_pointer(perlQJS *qjs, void *ptr) {
    /* Store pointer as external data in an object */
    JSValue obj = JS_NewObject(qjs->ctx);
    JS_SetPropertyStr(qjs->ctx, obj, "__ptr__",
        JS_NewInt64(qjs->ctx, (int64_t)(intptr_t)ptr));
    stack_push(qjs, obj);
}

/* Get pointer */
void *perl_get_pointer(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);
    if (!JS_IsObject(val)) return NULL;

    JSValue ptr_val = JS_GetPropertyStr(qjs->ctx, val, "__ptr__");
    int64_t ptr;
    JS_ToInt64(qjs->ctx, &ptr, ptr_val);
    JS_FreeValue(qjs->ctx, ptr_val);

    return (void *)(intptr_t)ptr;
}

/* Has property */
int perl_has_prop_string(perlQJS *qjs, int idx, const char *key) {
    JSValue obj = stack_get(qjs, idx);
    JSAtom atom = JS_NewAtom(qjs->ctx, key);
    int result = JS_HasProperty(qjs->ctx, obj, atom);
    JS_FreeAtom(qjs->ctx, atom);
    return result;
}

/* Set timeout */
void perl_duk_set_timeout(perlQJS *qjs, int timeout) {
    qjs->timeout = timeout;
    qjs->start_time = clock();
}

/* Resize memory */
void perl_duk_resize_memory(perlQJS *qjs, size_t max_memory) {
    qjs->max_memory = max_memory;
    JS_SetMemoryLimit(qjs->rt, max_memory);
}

/* Reset stack top */
void perl_duk_reset_top(perlQJS *qjs) {
    while (qjs->stack.top > 0) {
        perl_pop(qjs);
    }
}

/* Safe call wrapper */
int perl_duk_safe_call(perlQJS *qjs, SV *func, int nargs, int nrets) {
    dTHX;
    dSP;

    ENTER;
    SAVETMPS;
    PUSHMARK(SP);
    PUTBACK;

    int count = call_sv(func, G_SCALAR | G_EVAL);

    SPAGAIN;

    int ret = 0;
    if (SvTRUE(ERRSV)) {
        ret = 1;
    } else if (count > 0) {
        SV *result = POPs;
        if (SvIOK(result)) {
            ret = SvIV(result);
        }
    }

    PUTBACK;
    FREETMPS;
    LEAVE;

    return ret;
}

/* Push C function (Perl callback) */
void perl_push_c_function(perlQJS *qjs, SV *callback, int nargs) {
    dTHX;

    /* Store callback reference */
    if (qjs->callback_count >= qjs->callback_capacity) {
        qjs->callback_capacity *= 2;
        qjs->perl_callbacks = (SV **)realloc(qjs->perl_callbacks,
            sizeof(SV *) * qjs->callback_capacity);
    }
    qjs->perl_callbacks[qjs->callback_count++] = SvREFCNT_inc(callback);

    /* Create a JavaScript function that wraps the Perl callback */
    /* For now, push a placeholder - full implementation requires more work */
    JSValue func = JS_NewCFunction(qjs->ctx, NULL, "perl_callback", nargs);
    stack_push(qjs, func);
}

/* Free resources */
void perl_free_perl_duk(perlQJS *qjs) {
    dTHX;

    /* Free Perl callbacks */
    for (int i = 0; i < qjs->callback_count; i++) {
        SvREFCNT_dec(qjs->perl_callbacks[i]);
    }
    free(qjs->perl_callbacks);
    qjs->perl_callbacks = NULL;
    qjs->callback_count = 0;
}

/* Destroy heap */
void perl_destroy_heap(perlQJS *qjs) {
    stack_free(qjs);

    if (qjs->ctx) {
        JS_FreeContext(qjs->ctx);
        qjs->ctx = NULL;
    }

    if (qjs->rt) {
        JS_FreeRuntime(qjs->rt);
        qjs->rt = NULL;
    }

    free(qjs);
}

/* Check if SV is a number */
int duk_sv_is_number(SV *sv) {
    dTHX;
    if (SvIOK(sv) || SvNOK(sv)) return 1;
    return 0;
}

/* Get UTF-8 string */
SV *perl_duk_get_utf8_string(perlQJS *qjs, int idx) {
    dTHX;
    JSValue val = stack_get(qjs, idx);
    size_t len;
    const char *str = JS_ToCStringLen(qjs->ctx, &len, val);
    SV *sv = newSVpvn(str, len);
    SvUTF8_on(sv);
    JS_FreeCString(qjs->ctx, str);
    return sv;
}

/* Require context */
SV *perl_duk_require_context(perlQJS *qjs, int idx) {
    dTHX;
    /* Return self for now */
    SV *obj = newSViv((IV)qjs);
    SV *obj_ref = newRV_noinc(obj);
    sv_bless(obj_ref, gv_stashpv("QuickJS::Vm", GV_ADD));
    SvREADONLY_on(obj);
    return obj_ref;
}

/* Poke buffer (memory copy helper) */
void poke_buffer(IV to, IV from, IV sz) {
    memcpy((void *)to, (void *)from, sz);
}

/* Base64 encode */
const char *perl_base64_encode(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);

    /* Use JavaScript's btoa function */
    JSValue global = JS_GetGlobalObject(qjs->ctx);
    JSValue btoa = JS_GetPropertyStr(qjs->ctx, global, "btoa");

    if (JS_IsFunction(qjs->ctx, btoa)) {
        JSValue result = JS_Call(qjs->ctx, btoa, JS_UNDEFINED, 1, &val);
        JS_FreeValue(qjs->ctx, btoa);
        JS_FreeValue(qjs->ctx, global);

        if (!JS_IsException(result)) {
            /* Replace the value on stack */
            stack_set(qjs, idx, result);
            return JS_ToCString(qjs->ctx, result);
        }
        JS_FreeValue(qjs->ctx, result);
    }

    JS_FreeValue(qjs->ctx, btoa);
    JS_FreeValue(qjs->ctx, global);
    return NULL;
}

/* Base64 decode */
void perl_base64_decode(perlQJS *qjs, int idx) {
    JSValue val = stack_get(qjs, idx);

    /* Use JavaScript's atob function */
    JSValue global = JS_GetGlobalObject(qjs->ctx);
    JSValue atob = JS_GetPropertyStr(qjs->ctx, global, "atob");

    if (JS_IsFunction(qjs->ctx, atob)) {
        JSValue result = JS_Call(qjs->ctx, atob, JS_UNDEFINED, 1, &val);
        JS_FreeValue(qjs->ctx, atob);
        JS_FreeValue(qjs->ctx, global);

        if (!JS_IsException(result)) {
            stack_set(qjs, idx, result);
            return;
        }
        JS_FreeValue(qjs->ctx, result);
    }

    JS_FreeValue(qjs->ctx, atob);
    JS_FreeValue(qjs->ctx, global);
}
