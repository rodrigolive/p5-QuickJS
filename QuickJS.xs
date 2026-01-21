#define PERL_NO_GET_CONTEXT
#include "EXTERN.h"
#include "perl.h"
#include "XSUB.h"

#include "easyxs/easyxs.h"
#include "quickjs/quickjs.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* Duktape-compatible type constants */
#define DUK_TYPE_NONE       0
#define DUK_TYPE_UNDEFINED  1
#define DUK_TYPE_NULL       2
#define DUK_TYPE_BOOLEAN    3
#define DUK_TYPE_NUMBER     4
#define DUK_TYPE_STRING     5
#define DUK_TYPE_OBJECT     6
#define DUK_TYPE_BUFFER     7
#define DUK_TYPE_POINTER    8
#define DUK_TYPE_LIGHTFUNC  9

/* Main context structure */
typedef struct {
    JSContext *ctx;
    JSRuntime *rt;
    pid_t pid;
    size_t max_memory;
    int timeout;
    JSValue *stack;
    int stack_size;
    int stack_capacity;
    HV *callbacks;  /* Store Perl callbacks */
    JSValue current_function;  /* Currently executing function */
} perl_qjs_s;

/* Helper: Get context from SV */
static inline perl_qjs_s* get_qjs(pTHX_ SV *self) {
    if (!SvROK(self) || !SvOBJECT(SvRV(self))) {
        croak("Not a valid QuickJS::Vm object");
    }
    return (perl_qjs_s*)SvIV(SvRV(self));
}

/* Helper: Push value onto internal stack */
static void stack_push(pTHX_ perl_qjs_s *pqjs, JSValue val) {
    if (pqjs->stack_size >= pqjs->stack_capacity) {
        pqjs->stack_capacity = pqjs->stack_capacity ? pqjs->stack_capacity * 2 : 8;
        Renew(pqjs->stack, pqjs->stack_capacity, JSValue);
    }
    pqjs->stack[pqjs->stack_size++] = val;
}

/* Helper: Get stack value (negative indices from top) */
static JSValue stack_get(pTHX_ perl_qjs_s *pqjs, int idx) {
    if (idx < 0) {
        idx = pqjs->stack_size + idx;
    }
    if (idx < 0 || idx >= pqjs->stack_size) {
        return JS_UNDEFINED;
    }
    return pqjs->stack[idx];
}

/* Helper: Normalize index */
static int normalize_index(pTHX_ perl_qjs_s *pqjs, int idx) {
    if (idx < 0) {
        return pqjs->stack_size + idx;
    }
    return idx;
}

/* Helper: Convert JSValue to Perl SV */
static SV* jsvalue_to_sv(pTHX_ perl_qjs_s *pqjs, JSValue val);

/* Forward declaration for sv_to_jsvalue */
static JSValue sv_to_jsvalue(pTHX_ perl_qjs_s *pqjs, SV *sv);

/* Callback handler for Perl functions called from JavaScript */
static JSValue perl_callback_handler(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv, int magic, JSValue *func_data) {
    dTHX;
    perl_qjs_s *pqjs = (perl_qjs_s*) JS_GetContextOpaque(ctx);

    /* Extract the SV pointer from func_data[0] */
    SV *cb_sv = (SV*) JS_VALUE_GET_PTR(func_data[0]);

    /* Convert JS arguments to Perl SVs */
    dSP;
    ENTER;
    SAVETMPS;

    PUSHMARK(SP);
    for (int i = 0; i < argc; i++) {
        SV *arg = jsvalue_to_sv(aTHX_ pqjs, argv[i]);
        XPUSHs(sv_2mortal(arg));
    }
    PUTBACK;

    /* Call the Perl function */
    int count = call_sv(cb_sv, G_SCALAR | G_EVAL);

    SPAGAIN;

    JSValue result = JS_UNDEFINED;
    if (SvTRUE(ERRSV)) {
        /* Error occurred */
        result = JS_ThrowInternalError(ctx, "%s", SvPV_nolen(ERRSV));
    } else if (count > 0) {
        /* Convert return value to JS */
        SV *ret = POPs;
        result = sv_to_jsvalue(aTHX_ pqjs, ret);
    }

    PUTBACK;
    FREETMPS;
    LEAVE;

    return result;
}

/* Helper: Convert Perl SV to JSValue (with cycle detection) */
static JSValue sv_to_jsvalue_impl(pTHX_ perl_qjs_s *pqjs, SV *sv, HV *seen);

static JSValue sv_to_jsvalue_impl(pTHX_ perl_qjs_s *pqjs, SV *sv, HV *seen) {
    if (!SvOK(sv)) {
        return JS_UNDEFINED;
    }

    if (SvROK(sv)) {
        SV *rv = SvRV(sv);

        /* Boolean refs */
        if (SvIOK(rv) && !SvPOK(rv)) {
            int val = SvIV(rv);
            if (val == 0 || val == 1) {
                return JS_NewBool(pqjs->ctx, val);
            }
        }

        /* Check for cycles on arrays and hashes */
        if (SvTYPE(rv) == SVt_PVAV || SvTYPE(rv) == SVt_PVHV) {
            char key[32];
            snprintf(key, sizeof(key), "%p", (void*)rv);

            SV **cached = hv_fetch(seen, key, strlen(key), 0);
            if (cached && *cached) {
                /* Cycle detected, return the cached JSValue */
                JSValue *ptr = (JSValue*) SvPVX(*cached);
                return JS_DupValue(pqjs->ctx, *ptr);
            }
        }

        /* Array ref */
        if (SvTYPE(rv) == SVt_PVAV) {
            AV *av = (AV*)rv;
            JSValue arr = JS_NewArray(pqjs->ctx);

            /* Store in seen hash BEFORE recursing */
            char key[32];
            snprintf(key, sizeof(key), "%p", (void*)rv);
            SV *cache = newSVpv((char*)&arr, sizeof(JSValue));
            (void)hv_store(seen, key, strlen(key), cache, 0);

            I32 len = av_len(av) + 1;
            for (I32 i = 0; i < len; i++) {
                SV **elem = av_fetch(av, i, 0);
                JSValue jsval = elem ? sv_to_jsvalue_impl(aTHX_ pqjs, *elem, seen) : JS_UNDEFINED;
                JS_SetPropertyUint32(pqjs->ctx, arr, i, jsval);
            }
            return arr;
        }

        /* Hash ref */
        if (SvTYPE(rv) == SVt_PVHV) {
            HV *hv = (HV*)rv;
            JSValue obj = JS_NewObject(pqjs->ctx);

            /* Store in seen hash BEFORE recursing */
            char key[32];
            snprintf(key, sizeof(key), "%p", (void*)rv);
            SV *cache = newSVpv((char*)&obj, sizeof(JSValue));
            (void)hv_store(seen, key, strlen(key), cache, 0);

            hv_iterinit(hv);
            HE *entry;
            while ((entry = hv_iternext(hv))) {
                I32 keylen;
                char *hv_key = hv_iterkey(entry, &keylen);
                SV *val_sv = hv_iterval(hv, entry);
                JSValue jsval = sv_to_jsvalue_impl(aTHX_ pqjs, val_sv, seen);
                JS_SetPropertyStr(pqjs->ctx, obj, hv_key, jsval);
            }
            return obj;
        }

        /* Code ref */
        if (SvTYPE(rv) == SVt_PVCV) {
            /* Store callback in hash, keyed by address */
            /* Increment refcount so the CV isn't freed while we hold a reference */
            char key[32];
            snprintf(key, sizeof(key), "%p", (void*)sv);
            /* hv_store takes ownership, so we increment refcount */
            (void)hv_store(pqjs->callbacks, key, strlen(key), SvREFCNT_inc(sv), 0);

            /* Create JS function that calls back to Perl */
            /* Store the SV pointer in func_data so callback can access it */
            JSValue func_data = JS_MKPTR(JS_TAG_INT, (void*)sv);
            return JS_NewCFunctionData(pqjs->ctx, perl_callback_handler, 0, 0, 1, &func_data);
        }
    }

    /* Number */
    if (SvNOK(sv)) {
        return JS_NewFloat64(pqjs->ctx, SvNV(sv));
    }

    /* Integer */
    if (SvIOK(sv)) {
        return JS_NewInt32(pqjs->ctx, SvIV(sv));
    }

    /* String */
    if (SvPOK(sv)) {
        STRLEN len;
        const char *str = SvPVutf8(sv, len);
        return JS_NewStringLen(pqjs->ctx, str, len);
    }

    return JS_UNDEFINED;
}

static JSValue sv_to_jsvalue(pTHX_ perl_qjs_s *pqjs, SV *sv) {
    HV *seen = newHV();
    JSValue result = sv_to_jsvalue_impl(aTHX_ pqjs, sv, seen);
    SvREFCNT_dec((SV*)seen);
    return result;
}

/* Helper: Convert JSValue to Perl SV (with cycle detection) */
static SV* jsvalue_to_sv_impl(pTHX_ perl_qjs_s *pqjs, JSValue val, HV *seen);

static SV* jsvalue_to_sv_impl(pTHX_ perl_qjs_s *pqjs, JSValue val, HV *seen) {
    int tag = JS_VALUE_GET_TAG(val);

    switch (tag) {
        case JS_TAG_UNDEFINED:
            return &PL_sv_undef;

        case JS_TAG_NULL:
            return &PL_sv_undef;

        case JS_TAG_BOOL: {
            int bval = JS_VALUE_GET_BOOL(val);
            return newSViv(bval);
        }

        case JS_TAG_INT: {
            int ival = JS_VALUE_GET_INT(val);
            return newSViv(ival);
        }

        case JS_TAG_FLOAT64: {
            double dval = JS_VALUE_GET_FLOAT64(val);
            return newSVnv(dval);
        }

        case JS_TAG_STRING: {
            size_t len;
            const char *str = JS_ToCStringLen(pqjs->ctx, &len, val);
            if (!str) return &PL_sv_undef;
            SV *sv = newSVpvn(str, len);
            SvUTF8_on(sv);
            JS_FreeCString(pqjs->ctx, str);
            return sv;
        }

        case JS_TAG_OBJECT: {
            /* Check for cycles */
            char key[32];
            snprintf(key, sizeof(key), "%p", JS_VALUE_GET_PTR(val));

            SV **cached = hv_fetch(seen, key, strlen(key), 0);
            if (cached && *cached) {
                /* Cycle detected, return reference to existing structure */
                return SvREFCNT_inc(*cached);
            }

            /* Check if it's an array */
            if (JS_IsArray(pqjs->ctx, val)) {
                JSValue len_val = JS_GetPropertyStr(pqjs->ctx, val, "length");
                uint32_t len;
                JS_ToUint32(pqjs->ctx, &len, len_val);
                JS_FreeValue(pqjs->ctx, len_val);

                AV *av = newAV();
                av_extend(av, len - 1);
                SV *ref = newRV_noinc((SV*)av);

                /* Store reference in seen hash BEFORE recursing */
                (void)hv_store(seen, key, strlen(key), SvREFCNT_inc(ref), 0);

                for (uint32_t i = 0; i < len; i++) {
                    JSValue elem = JS_GetPropertyUint32(pqjs->ctx, val, i);
                    SV *sv = jsvalue_to_sv_impl(aTHX_ pqjs, elem, seen);
                    /* av_store takes ownership of the SV */
                    av_store(av, i, sv);
                    JS_FreeValue(pqjs->ctx, elem);
                }

                return ref;
            }

            /* Regular object */
            HV *hv = newHV();
            SV *ref = newRV_noinc((SV*)hv);

            /* Store reference in seen hash BEFORE recursing */
            (void)hv_store(seen, key, strlen(key), SvREFCNT_inc(ref), 0);

            JSPropertyEnum *props;
            uint32_t prop_count;

            if (JS_GetOwnPropertyNames(pqjs->ctx, &props, &prop_count, val, JS_GPN_STRING_MASK) == 0) {
                for (uint32_t i = 0; i < prop_count; i++) {
                    JSValue key_val = JS_AtomToString(pqjs->ctx, props[i].atom);
                    size_t key_len;
                    const char *key_str = JS_ToCStringLen(pqjs->ctx, &key_len, key_val);

                    JSValue prop_val = JS_GetProperty(pqjs->ctx, val, props[i].atom);
                    SV *sv = jsvalue_to_sv_impl(aTHX_ pqjs, prop_val, seen);
                    /* hv_store takes ownership of the SV */
                    (void)hv_store(hv, key_str, key_len, sv, 0);

                    JS_FreeCString(pqjs->ctx, key_str);
                    JS_FreeValue(pqjs->ctx, key_val);
                    JS_FreeValue(pqjs->ctx, prop_val);
                    JS_FreeAtom(pqjs->ctx, props[i].atom);
                }
                js_free(pqjs->ctx, props);
            }

            return ref;
        }

        default:
            return &PL_sv_undef;
    }
}

static SV* jsvalue_to_sv(pTHX_ perl_qjs_s *pqjs, JSValue val) {
    HV *seen = newHV();
    SV *result = jsvalue_to_sv_impl(aTHX_ pqjs, val, seen);
    /* The hash destruction will automatically handle the stored SVs */
    SvREFCNT_dec((SV*)seen);
    return result;
}

/* Helper: Get JS type from JSValue */
static int jsvalue_get_type(pTHX_ perl_qjs_s *pqjs, JSValue val) {
    int tag = JS_VALUE_GET_TAG(val);

    switch (tag) {
        case JS_TAG_UNDEFINED: return DUK_TYPE_UNDEFINED;
        case JS_TAG_NULL: return DUK_TYPE_NULL;
        case JS_TAG_BOOL: return DUK_TYPE_BOOLEAN;
        case JS_TAG_INT:
        case JS_TAG_FLOAT64: return DUK_TYPE_NUMBER;
        case JS_TAG_STRING: return DUK_TYPE_STRING;
        case JS_TAG_OBJECT: return DUK_TYPE_OBJECT;
        default: return DUK_TYPE_NONE;
    }
}

MODULE = QuickJS    PACKAGE = QuickJS::Vm

PROTOTYPES: DISABLE

SV *
perl_qjs_new(classname, max_memory, timeout)
    const char *classname
    size_t max_memory
    int timeout
    CODE:
        perl_qjs_s *pqjs;
        Newxz(pqjs, 1, perl_qjs_s);

        pqjs->rt = JS_NewRuntime();
        if (!pqjs->rt) {
            Safefree(pqjs);
            croak("Failed to create QuickJS runtime");
        }

        if (max_memory > 0) {
            JS_SetMemoryLimit(pqjs->rt, max_memory);
        }
        pqjs->max_memory = max_memory;
        pqjs->timeout = timeout;

        pqjs->ctx = JS_NewContext(pqjs->rt);
        if (!pqjs->ctx) {
            JS_FreeRuntime(pqjs->rt);
            Safefree(pqjs);
            croak("Failed to create QuickJS context");
        }

        pqjs->pid = getpid();
        pqjs->stack = NULL;
        pqjs->stack_size = 0;
        pqjs->stack_capacity = 0;
        pqjs->callbacks = newHV();
        pqjs->current_function = JS_UNDEFINED;

        /* Set context opaque so callbacks can find pqjs */
        JS_SetContextOpaque(pqjs->ctx, pqjs);

        SV *obj = newSV(0);
        sv_setiv(obj, PTR2IV(pqjs));
        RETVAL = sv_bless(newRV_noinc(obj), gv_stashpv(classname, GV_ADD));
    OUTPUT:
        RETVAL

void
DESTROY(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);

        /* Free stack */
        if (pqjs->stack) {
            for (int i = 0; i < pqjs->stack_size; i++) {
                JS_FreeValue(pqjs->ctx, pqjs->stack[i]);
            }
            Safefree(pqjs->stack);
        }

        /* Free callbacks */
        if (pqjs->callbacks) {
            SvREFCNT_dec((SV*)pqjs->callbacks);
        }

        /* Free context and runtime */
        if (pqjs->ctx) {
            JS_FreeContext(pqjs->ctx);
        }
        if (pqjs->rt) {
            JS_FreeRuntime(pqjs->rt);
        }

        Safefree(pqjs);

void
push_undefined(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        stack_push(aTHX_ pqjs, JS_UNDEFINED);

void
push_null(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        stack_push(aTHX_ pqjs, JS_NULL);

void
push_true(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        stack_push(aTHX_ pqjs, JS_TRUE);

void
push_false(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        stack_push(aTHX_ pqjs, JS_FALSE);

void
push_number(self, num)
    SV *self
    double num
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        stack_push(aTHX_ pqjs, JS_NewFloat64(pqjs->ctx, num));

void
push_int(self, num)
    SV *self
    int num
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        stack_push(aTHX_ pqjs, JS_NewInt32(pqjs->ctx, num));

void
push_string(self, str)
    SV *self
    const char *str
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        stack_push(aTHX_ pqjs, JS_NewString(pqjs->ctx, str));

void
push_lstring(self, str, len)
    SV *self
    const char *str
    size_t len
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        stack_push(aTHX_ pqjs, JS_NewStringLen(pqjs->ctx, str, len));

int
push_object(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        stack_push(aTHX_ pqjs, JS_NewObject(pqjs->ctx));
        RETVAL = pqjs->stack_size - 1;
    OUTPUT:
        RETVAL

int
push_array(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        stack_push(aTHX_ pqjs, JS_NewArray(pqjs->ctx));
        RETVAL = pqjs->stack_size - 1;
    OUTPUT:
        RETVAL

int
push_c_function(self, cb, nargs)
    SV *self
    SV *cb
    int nargs
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);

        /* Store callback */
        char key[32];
        snprintf(key, sizeof(key), "%p", (void*)cb);
        (void)hv_store(pqjs->callbacks, key, strlen(key), SvREFCNT_inc(cb), 0);

        /* Create JS function - simple version with just callback pointer */
        JSValue func_data = JS_MKPTR(JS_TAG_INT, (void*)cb);
        JSValue func = JS_NewCFunctionData(pqjs->ctx, perl_callback_handler, nargs, 0, 1, &func_data);

        /* Store the function so it can be pushed later with push_current_function */
        pqjs->current_function = JS_DupValue(pqjs->ctx, func);

        stack_push(aTHX_ pqjs, func);
        RETVAL = pqjs->stack_size - 1;
    OUTPUT:
        RETVAL

void
push_current_function(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (!JS_IsUndefined(pqjs->current_function)) {
            stack_push(aTHX_ pqjs, JS_DupValue(pqjs->ctx, pqjs->current_function));
        } else {
            stack_push(aTHX_ pqjs, JS_UNDEFINED);
        }

void
pop(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size > 0) {
            JS_FreeValue(pqjs->ctx, pqjs->stack[--pqjs->stack_size]);
        }

void
pop_n(self, n)
    SV *self
    int n
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        while (n-- > 0 && pqjs->stack_size > 0) {
            JS_FreeValue(pqjs->ctx, pqjs->stack[--pqjs->stack_size]);
        }

void
pop_2(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size > 0) {
            JS_FreeValue(pqjs->ctx, pqjs->stack[--pqjs->stack_size]);
        }
        if (pqjs->stack_size > 0) {
            JS_FreeValue(pqjs->ctx, pqjs->stack[--pqjs->stack_size]);
        }

int
get_top(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        RETVAL = pqjs->stack_size;
    OUTPUT:
        RETVAL

int
get_type(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        RETVAL = jsvalue_get_type(aTHX_ pqjs, val);
    OUTPUT:
        RETVAL

const char *
get_string(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        RETVAL = JS_ToCString(pqjs->ctx, val);
    OUTPUT:
        RETVAL

double
get_number(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        if (JS_VALUE_GET_TAG(val) == JS_TAG_FLOAT64) {
            RETVAL = JS_VALUE_GET_FLOAT64(val);
        } else if (JS_VALUE_GET_TAG(val) == JS_TAG_INT) {
            RETVAL = (double)JS_VALUE_GET_INT(val);
        } else {
            double d;
            JS_ToFloat64(pqjs->ctx, &d, val);
            RETVAL = d;
        }
    OUTPUT:
        RETVAL

double
require_number(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        if (JS_VALUE_GET_TAG(val) == JS_TAG_FLOAT64) {
            RETVAL = JS_VALUE_GET_FLOAT64(val);
        } else if (JS_VALUE_GET_TAG(val) == JS_TAG_INT) {
            RETVAL = (double)JS_VALUE_GET_INT(val);
        } else {
            double d;
            if (JS_ToFloat64(pqjs->ctx, &d, val) < 0) {
                croak("Value at index %d is not a number", idx);
            }
            RETVAL = d;
        }
    OUTPUT:
        RETVAL

int
get_int(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        if (JS_VALUE_GET_TAG(val) == JS_TAG_INT) {
            RETVAL = JS_VALUE_GET_INT(val);
        } else {
            int32_t i;
            JS_ToInt32(pqjs->ctx, &i, val);
            RETVAL = i;
        }
    OUTPUT:
        RETVAL

int
get_boolean(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        RETVAL = JS_ToBool(pqjs->ctx, val);
    OUTPUT:
        RETVAL

int
is_function(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        RETVAL = JS_IsFunction(pqjs->ctx, val);
    OUTPUT:
        RETVAL

int
is_array(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        RETVAL = JS_IsArray(pqjs->ctx, val);
    OUTPUT:
        RETVAL

int
is_object(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        RETVAL = (JS_VALUE_GET_TAG(val) == JS_TAG_OBJECT);
    OUTPUT:
        RETVAL

int
is_string(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        RETVAL = (JS_VALUE_GET_TAG(val) == JS_TAG_STRING);
    OUTPUT:
        RETVAL

int
is_number(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        int tag = JS_VALUE_GET_TAG(val);
        RETVAL = (tag == JS_TAG_INT || tag == JS_TAG_FLOAT64);
    OUTPUT:
        RETVAL

int
is_error(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        RETVAL = JS_IsError(pqjs->ctx, val);
    OUTPUT:
        RETVAL

int
get_error_code(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        /* QuickJS doesn't have error codes like Duktape, return 1 for any error */
        RETVAL = JS_IsError(pqjs->ctx, val) ? 1 : 0;
    OUTPUT:
        RETVAL

void
dup(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        stack_push(aTHX_ pqjs, JS_DupValue(pqjs->ctx, val));

int
get_prop_string(self, idx, key)
    SV *self
    int idx
    const char *key
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue obj = stack_get(aTHX_ pqjs, idx);
        JSValue val = JS_GetPropertyStr(pqjs->ctx, obj, key);
        stack_push(aTHX_ pqjs, val);
        RETVAL = !JS_IsException(val);
    OUTPUT:
        RETVAL

int
put_prop_string(self, idx, key)
    SV *self
    int idx
    const char *key
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size < 1) {
            RETVAL = 0;
        } else {
            JSValue val = pqjs->stack[--pqjs->stack_size];
            JSValue obj = stack_get(aTHX_ pqjs, idx);
            int ret = JS_SetPropertyStr(pqjs->ctx, obj, key, val);
            RETVAL = (ret >= 0);
        }
    OUTPUT:
        RETVAL

int
put_prop(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size < 2) {
            RETVAL = 0;
        } else {
            JSValue val = pqjs->stack[--pqjs->stack_size];
            JSValue key = pqjs->stack[--pqjs->stack_size];
            JSValue obj = stack_get(aTHX_ pqjs, idx);

            const char *key_str = JS_ToCString(pqjs->ctx, key);
            int ret = JS_SetPropertyStr(pqjs->ctx, obj, key_str, val);
            JS_FreeCString(pqjs->ctx, key_str);
            JS_FreeValue(pqjs->ctx, key);

            RETVAL = (ret >= 0);
        }
    OUTPUT:
        RETVAL

int
put_prop_index(self, obj_idx, arr_idx)
    SV *self
    int obj_idx
    int arr_idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size < 1) {
            RETVAL = 0;
        } else {
            JSValue val = pqjs->stack[--pqjs->stack_size];
            JSValue obj = stack_get(aTHX_ pqjs, obj_idx);
            int ret = JS_SetPropertyUint32(pqjs->ctx, obj, arr_idx, val);
            RETVAL = (ret >= 0);
        }
    OUTPUT:
        RETVAL

int
get_prop_index(self, obj_idx, arr_idx)
    SV *self
    int obj_idx
    int arr_idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue obj = stack_get(aTHX_ pqjs, obj_idx);
        JSValue val = JS_GetPropertyUint32(pqjs->ctx, obj, arr_idx);
        stack_push(aTHX_ pqjs, val);
        RETVAL = !JS_IsException(val);
    OUTPUT:
        RETVAL

int
del_prop(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size < 1) {
            RETVAL = 0;
        } else {
            JSValue key = pqjs->stack[--pqjs->stack_size];
            JSValue obj = stack_get(aTHX_ pqjs, idx);

            JSAtom atom = JS_ValueToAtom(pqjs->ctx, key);
            int ret = JS_DeleteProperty(pqjs->ctx, obj, atom, 0);
            JS_FreeAtom(pqjs->ctx, atom);
            JS_FreeValue(pqjs->ctx, key);

            RETVAL = (ret >= 0);
        }
    OUTPUT:
        RETVAL

int
eval_string(self, code)
    SV *self
    const char *code
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = JS_Eval(pqjs->ctx, code, strlen(code), "<eval>", JS_EVAL_TYPE_GLOBAL);

        if (JS_IsException(val)) {
            stack_push(aTHX_ pqjs, val);
            RETVAL = -1;
        } else {
            stack_push(aTHX_ pqjs, val);
            RETVAL = 0;
        }
    OUTPUT:
        RETVAL

int
peval_string(self, code)
    SV *self
    const char *code
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = JS_Eval(pqjs->ctx, code, strlen(code), "<eval>", JS_EVAL_TYPE_GLOBAL);

        if (JS_IsException(val)) {
            JSValue exc = JS_GetException(pqjs->ctx);
            JS_FreeValue(pqjs->ctx, val);
            stack_push(aTHX_ pqjs, exc);
            RETVAL = -1;
        } else {
            stack_push(aTHX_ pqjs, val);
            RETVAL = 0;
        }
    OUTPUT:
        RETVAL

int
eval(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size < 1) {
            RETVAL = -1;
        } else {
            JSValue code_val = pqjs->stack[--pqjs->stack_size];
            const char *code = JS_ToCString(pqjs->ctx, code_val);

            JSValue result = JS_Eval(pqjs->ctx, code, strlen(code), "<eval>", JS_EVAL_TYPE_GLOBAL);
            JS_FreeCString(pqjs->ctx, code);
            JS_FreeValue(pqjs->ctx, code_val);

            if (JS_IsException(result)) {
                stack_push(aTHX_ pqjs, result);
                RETVAL = -1;
            } else {
                stack_push(aTHX_ pqjs, result);
                RETVAL = 0;
            }
        }
    OUTPUT:
        RETVAL

int
peval(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size < 1) {
            RETVAL = -1;
        } else {
            JSValue code_val = pqjs->stack[--pqjs->stack_size];
            const char *code = JS_ToCString(pqjs->ctx, code_val);

            JSValue result = JS_Eval(pqjs->ctx, code, strlen(code), "<eval>", JS_EVAL_TYPE_GLOBAL);
            JS_FreeCString(pqjs->ctx, code);
            JS_FreeValue(pqjs->ctx, code_val);

            if (JS_IsException(result)) {
                JSValue exc = JS_GetException(pqjs->ctx);
                JS_FreeValue(pqjs->ctx, result);
                stack_push(aTHX_ pqjs, exc);
                RETVAL = -1;
            } else {
                stack_push(aTHX_ pqjs, result);
                RETVAL = 0;
            }
        }
    OUTPUT:
        RETVAL

int
call(self, nargs)
    SV *self
    int nargs
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size < nargs + 1) {
            RETVAL = -1;
        } else {
            JSValue *args = &pqjs->stack[pqjs->stack_size - nargs];
            JSValue func = pqjs->stack[pqjs->stack_size - nargs - 1];

            JSValue result = JS_Call(pqjs->ctx, func, JS_UNDEFINED, nargs, args);

            /* Pop args and func */
            pqjs->stack_size -= nargs + 1;
            for (int i = 0; i <= nargs; i++) {
                JS_FreeValue(pqjs->ctx, args[i - 1]);
            }

            if (JS_IsException(result)) {
                stack_push(aTHX_ pqjs, result);
                RETVAL = -1;
            } else {
                stack_push(aTHX_ pqjs, result);
                RETVAL = 0;
            }
        }
    OUTPUT:
        RETVAL

int
pcall(self, nargs)
    SV *self
    int nargs
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size < nargs + 1) {
            RETVAL = -1;
        } else {
            JSValue *args = &pqjs->stack[pqjs->stack_size - nargs];
            JSValue func = pqjs->stack[pqjs->stack_size - nargs - 1];

            JSValue result = JS_Call(pqjs->ctx, func, JS_UNDEFINED, nargs, args);

            /* Pop args and func */
            pqjs->stack_size -= nargs + 1;
            for (int i = 0; i <= nargs; i++) {
                JS_FreeValue(pqjs->ctx, args[i - 1]);
            }

            if (JS_IsException(result)) {
                JSValue exc = JS_GetException(pqjs->ctx);
                JS_FreeValue(pqjs->ctx, result);
                stack_push(aTHX_ pqjs, exc);
                RETVAL = -1;
            } else {
                stack_push(aTHX_ pqjs, result);
                RETVAL = 0;
            }
        }
    OUTPUT:
        RETVAL

int
call_method(self, nargs)
    SV *self
    int nargs
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size < nargs + 2) {
            RETVAL = -1;
        } else {
            JSValue *args = &pqjs->stack[pqjs->stack_size - nargs];
            JSValue method = pqjs->stack[pqjs->stack_size - nargs - 1];
            JSValue obj = pqjs->stack[pqjs->stack_size - nargs - 2];

            JSValue result = JS_Call(pqjs->ctx, method, obj, nargs, args);

            /* Pop args, method and obj */
            pqjs->stack_size -= nargs + 2;
            for (int i = 0; i < nargs + 2; i++) {
                JS_FreeValue(pqjs->ctx, pqjs->stack[pqjs->stack_size + i]);
            }

            if (JS_IsException(result)) {
                stack_push(aTHX_ pqjs, result);
                RETVAL = -1;
            } else {
                stack_push(aTHX_ pqjs, result);
                RETVAL = 0;
            }
        }
    OUTPUT:
        RETVAL

int
pcall_method(self, nargs)
    SV *self
    int nargs
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size < nargs + 2) {
            RETVAL = -1;
        } else {
            JSValue *args = &pqjs->stack[pqjs->stack_size - nargs];
            JSValue method = pqjs->stack[pqjs->stack_size - nargs - 1];
            JSValue obj = pqjs->stack[pqjs->stack_size - nargs - 2];

            JSValue result = JS_Call(pqjs->ctx, method, obj, nargs, args);

            /* Pop args, method and obj */
            pqjs->stack_size -= nargs + 2;
            for (int i = 0; i < nargs + 2; i++) {
                JS_FreeValue(pqjs->ctx, pqjs->stack[pqjs->stack_size + i]);
            }

            if (JS_IsException(result)) {
                JSValue exc = JS_GetException(pqjs->ctx);
                JS_FreeValue(pqjs->ctx, result);
                stack_push(aTHX_ pqjs, exc);
                RETVAL = -1;
            } else {
                stack_push(aTHX_ pqjs, result);
                RETVAL = 0;
            }
        }
    OUTPUT:
        RETVAL

int
pnew(self, nargs)
    SV *self
    int nargs
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size < nargs + 1) {
            RETVAL = -1;
        } else {
            JSValue *args = &pqjs->stack[pqjs->stack_size - nargs];
            JSValue constructor = pqjs->stack[pqjs->stack_size - nargs - 1];

            JSValue result = JS_CallConstructor(pqjs->ctx, constructor, nargs, args);

            /* Pop args and constructor */
            pqjs->stack_size -= nargs + 1;
            for (int i = 0; i <= nargs; i++) {
                JS_FreeValue(pqjs->ctx, args[i - 1]);
            }

            if (JS_IsException(result)) {
                JSValue exc = JS_GetException(pqjs->ctx);
                JS_FreeValue(pqjs->ctx, result);
                stack_push(aTHX_ pqjs, exc);
                RETVAL = -1;
            } else {
                stack_push(aTHX_ pqjs, result);
                RETVAL = 0;
            }
        }
    OUTPUT:
        RETVAL

void
push_global_object(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue global = JS_GetGlobalObject(pqjs->ctx);
        stack_push(aTHX_ pqjs, global);

void
push_global_stash(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue global = JS_GetGlobalObject(pqjs->ctx);
        stack_push(aTHX_ pqjs, global);

int
get_global_string(self, key)
    SV *self
    const char *key
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue global = JS_GetGlobalObject(pqjs->ctx);
        JSValue val = JS_GetPropertyStr(pqjs->ctx, global, key);
        JS_FreeValue(pqjs->ctx, global);
        stack_push(aTHX_ pqjs, val);
        RETVAL = !JS_IsException(val);
    OUTPUT:
        RETVAL

int
put_global_string(self, key)
    SV *self
    const char *key
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size < 1) {
            RETVAL = 0;
        } else {
            JSValue val = pqjs->stack[--pqjs->stack_size];
            JSValue global = JS_GetGlobalObject(pqjs->ctx);
            int ret = JS_SetPropertyStr(pqjs->ctx, global, key, val);
            JS_FreeValue(pqjs->ctx, global);
            RETVAL = (ret >= 0);
        }
    OUTPUT:
        RETVAL

const char *
safe_to_string(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        RETVAL = JS_ToCString(pqjs->ctx, val);
    OUTPUT:
        RETVAL

void *
get_heapptr(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        RETVAL = JS_VALUE_GET_PTR(val);
    OUTPUT:
        RETVAL

void
push_heapptr(self, ptr)
    SV *self
    void *ptr
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = JS_MKPTR(JS_TAG_OBJECT, ptr);
        stack_push(aTHX_ pqjs, JS_DupValue(pqjs->ctx, val));

void *
require_heapptr(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        if (JS_VALUE_GET_TAG(val) != JS_TAG_OBJECT) {
            croak("Not an object at index %d", idx);
        }
        RETVAL = JS_VALUE_GET_PTR(val);
    OUTPUT:
        RETVAL

void
push_this(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        stack_push(aTHX_ pqjs, JS_UNDEFINED);

void
enum(self, idx, flags)
    SV *self
    int idx
    int flags
    CODE:
        /* Not implemented yet */

int
next(self, enum_idx, get_value)
    SV *self
    int enum_idx
    int get_value
    CODE:
        /* Not implemented yet */
        RETVAL = 0;
    OUTPUT:
        RETVAL

void
set_finalizer(self, idx)
    SV *self
    int idx
    CODE:
        /* Not implemented yet */

void *
push_fixed_buffer(self, size)
    SV *self
    size_t size
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue buf = JS_NewArrayBuffer(pqjs->ctx, NULL, size, NULL, NULL, 0);
        stack_push(aTHX_ pqjs, buf);
        size_t psize;
        RETVAL = JS_GetArrayBuffer(pqjs->ctx, &psize, buf);
    OUTPUT:
        RETVAL

void *
get_buffer_data(self, idx, out_size)
    SV *self
    int idx
    size_t &out_size
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        RETVAL = JS_GetArrayBuffer(pqjs->ctx, &out_size, val);
    OUTPUT:
        RETVAL
        out_size

void
push_pointer(self, ptr)
    SV *self
    void *ptr
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        /* QuickJS doesn't have native pointer type, use integer */
        stack_push(aTHX_ pqjs, JS_NewInt64(pqjs->ctx, (int64_t)ptr));

void *
get_pointer(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        int64_t i;
        JS_ToInt64(pqjs->ctx, &i, val);
        RETVAL = (void*)i;
    OUTPUT:
        RETVAL

int
has_prop_string(self, idx, key)
    SV *self
    int idx
    const char *key
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue obj = stack_get(aTHX_ pqjs, idx);
        JSAtom atom = JS_NewAtom(pqjs->ctx, key);
        RETVAL = JS_HasProperty(pqjs->ctx, obj, atom);
        JS_FreeAtom(pqjs->ctx, atom);
    OUTPUT:
        RETVAL

void
perl_duk_set_timeout(self, timeout)
    SV *self
    int timeout
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        pqjs->timeout = timeout;

void
perl_duk_resize_memory(self, max_memory)
    SV *self
    size_t max_memory
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        pqjs->max_memory = max_memory;
        JS_SetMemoryLimit(pqjs->rt, max_memory);

void
perl_duk_reset_top(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        while (pqjs->stack_size > 0) {
            JS_FreeValue(pqjs->ctx, pqjs->stack[--pqjs->stack_size]);
        }

int
perl_duk_safe_call(self, func, nargs, nrets)
    SV *self
    SV *func
    int nargs
    int nrets
    CODE:
        /* Not implemented yet */
        RETVAL = -1;
    OUTPUT:
        RETVAL

void
perl_push_c_function(self, callback, nargs)
    SV *self
    SV *callback
    int nargs
    CODE:
        /* Store callback for later */
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        char key[32];
        snprintf(key, sizeof(key), "%p", (void*)callback);
        /* hv_store takes ownership, so we increment refcount */
        (void)hv_store(pqjs->callbacks, key, strlen(key), SvREFCNT_inc(callback), 0);

        /* Push placeholder function */
        stack_push(aTHX_ pqjs, JS_NewObject(pqjs->ctx));

void
free_perl_duk(self)
    SV *self
    CODE:
        /* Handled by DESTROY */

void
destroy_heap(self)
    SV *self
    CODE:
        /* Handled by DESTROY */

int
duk_sv_is_number(sv)
    SV *sv
    CODE:
        RETVAL = (SvNOK(sv) || SvIOK(sv));
    OUTPUT:
        RETVAL

SV *
perl_duk_get_utf8_string(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        size_t len;
        const char *str = JS_ToCStringLen(pqjs->ctx, &len, val);
        if (!str) {
            RETVAL = &PL_sv_undef;
        } else {
            RETVAL = newSVpvn(str, len);
            SvUTF8_on(RETVAL);
            JS_FreeCString(pqjs->ctx, str);
        }
    OUTPUT:
        RETVAL

SV *
perl_duk_require_context(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        RETVAL = jsvalue_to_sv(aTHX_ pqjs, stack_get(aTHX_ pqjs, idx));
    OUTPUT:
        RETVAL

void
poke_buffer(to, from, sz)
    IV to
    IV from
    IV sz
    CODE:
        memcpy((void*)to, (void*)from, sz);

const char *
base64_encode(self, idx)
    SV *self
    int idx
    CODE:
        /* Not implemented yet */
        RETVAL = "";
    OUTPUT:
        RETVAL

void
base64_decode(self, idx)
    SV *self
    int idx
    CODE:
        /* Not implemented yet */

void
push_perl(self, val)
    SV *self
    SV *val
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue jsval = sv_to_jsvalue(aTHX_ pqjs, val);
        stack_push(aTHX_ pqjs, jsval);

SV *
to_perl(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        RETVAL = jsvalue_to_sv(aTHX_ pqjs, stack_get(aTHX_ pqjs, idx));
    OUTPUT:
        RETVAL

void
throw(self)
    SV *self
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (pqjs->stack_size > 0) {
            JSValue exc = pqjs->stack[--pqjs->stack_size];
            JS_Throw(pqjs->ctx, exc);
        }
