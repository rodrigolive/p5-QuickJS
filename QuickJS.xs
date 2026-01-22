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

#define QJS_THROW_MARKER "__QJS_THROW__"

typedef struct perl_callback_data {
    SV *cb;
    JSValue func;
    int return_count;
    int nargs;
    struct perl_callback_data *next;
} perl_callback_data;

typedef struct qjs_jsfunc_wrap qjs_jsfunc_wrap;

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
    JSValue current_this;
    int exception_thrown;
    int callback_depth;
    perl_callback_data *callback_data;
    qjs_jsfunc_wrap *jsfunc_wrappers;
    perl_callback_data **callback_index;
    int callback_index_len;
    int callback_index_cap;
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

static char *normalize_function_string(const char *str, size_t len, size_t *out_len) {
    char *buf;
    size_t j = 0;
    int in_space = 0;

    Newx(buf, len + 1, char);
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)str[i];
        if (c == ' ' || c == '\n' || c == '\r' || c == '\t' || c == '\f' || c == '\v') {
            if (!in_space) {
                buf[j++] = ' ';
                in_space = 1;
            }
        } else {
            buf[j++] = (char)c;
            in_space = 0;
        }
    }
    if (j > 0 && buf[j - 1] == ' ') {
        j--;
    }
    if (j > 0 && buf[0] == ' ') {
        memmove(buf, buf + 1, j - 1);
        j--;
    }
    buf[j] = '\0';
    if (out_len) {
        *out_len = j;
    }
    return buf;
}

static char *replace_all(const char *str, size_t len, const char *from, const char *to, size_t *out_len) {
    const char *p = str;
    size_t from_len = strlen(from);
    size_t to_len = strlen(to);
    size_t count = 0;

    while ((p = strstr(p, from)) != NULL) {
        count++;
        p += from_len;
    }

    if (!count) {
        return NULL;
    }

    size_t new_len = len + count * (to_len - from_len);
    char *out;
    Newx(out, new_len + 1, char);

    const char *src = str;
    char *dst = out;
    while ((p = strstr(src, from)) != NULL) {
        size_t chunk = (size_t)(p - src);
        memcpy(dst, src, chunk);
        dst += chunk;
        memcpy(dst, to, to_len);
        dst += to_len;
        src = p + from_len;
    }
    size_t rest = len - (size_t)(src - str);
    memcpy(dst, src, rest);
    dst += rest;
    *dst = '\0';

    if (out_len) {
        *out_len = new_len;
    }
    return out;
}

static char *normalize_error_string(const char *str, size_t len, size_t *out_len) {
    size_t tmp_len = len;
    char *tmp = replace_all(str, len, "not a function", "not callable", &tmp_len);
    const char *mid = tmp ? tmp : str;
    size_t mid_len = tmp ? tmp_len : len;

    size_t out_len_local = mid_len;
    char *out = replace_all(mid, mid_len, " is not defined", " undefined", &out_len_local);

    if (tmp && out) {
        Safefree(tmp);
    }

    if (out) {
        if (out_len) {
            *out_len = out_len_local;
        }
        return out;
    }

    if (tmp) {
        if (out_len) {
            *out_len = tmp_len;
        }
        return tmp;
    }

    return NULL;
}

static char *qjs_copy_string(const char *str, size_t len) {
    char *buf;
    Newx(buf, len + 1, char);
    memcpy(buf, str, len);
    buf[len] = '\0';
    return buf;
}

static int qjs_is_pointer_obj(pTHX_ perl_qjs_s *pqjs, JSValueConst val) {
    if (JS_VALUE_GET_TAG(val) != JS_TAG_OBJECT) {
        return 0;
    }
    JSAtom atom_val = JS_NewAtom(pqjs->ctx, "__qjs_pointer_value");
    JSAtom atom_obj = JS_NewAtom(pqjs->ctx, "__qjs_pointer_object");
    int has_val = JS_HasProperty(pqjs->ctx, val, atom_val);
    int has_obj = JS_HasProperty(pqjs->ctx, val, atom_obj);
    JS_FreeAtom(pqjs->ctx, atom_val);
    JS_FreeAtom(pqjs->ctx, atom_obj);
    return (has_val > 0 || has_obj > 0);
}

static void *qjs_get_pointer(pTHX_ perl_qjs_s *pqjs, JSValueConst val) {
    if (!qjs_is_pointer_obj(aTHX_ pqjs, val)) {
        return NULL;
    }
    JSValue v = JS_GetPropertyStr(pqjs->ctx, val, "__qjs_pointer_value");
    if (!JS_IsException(v) && !JS_IsUndefined(v)) {
        int64_t i = 0;
        JS_ToInt64(pqjs->ctx, &i, v);
        JS_FreeValue(pqjs->ctx, v);
        return (void *)i;
    }
    JS_FreeValue(pqjs->ctx, v);

    JSValue o = JS_GetPropertyStr(pqjs->ctx, val, "__qjs_pointer_object");
    if (!JS_IsException(o) && !JS_IsUndefined(o)) {
        void *ptr = JS_VALUE_GET_PTR(o);
        JS_FreeValue(pqjs->ctx, o);
        return ptr;
    }
    JS_FreeValue(pqjs->ctx, o);
    return NULL;
}

static int qjs_is_buffer_obj(pTHX_ perl_qjs_s *pqjs, JSValueConst val) {
    if (JS_VALUE_GET_TAG(val) != JS_TAG_OBJECT) {
        return 0;
    }
    size_t len;
    if (JS_GetArrayBuffer(pqjs->ctx, &len, val)) {
        return 1;
    }
    JSValue buf = JS_GetTypedArrayBuffer(pqjs->ctx, val, NULL, NULL, NULL);
    if (JS_IsException(buf)) {
        JSValue exc = JS_GetException(pqjs->ctx);
        JS_FreeValue(pqjs->ctx, exc);
        return 0;
    }
    JS_FreeValue(pqjs->ctx, buf);
    return 1;
}

/* Forward declaration for type helper used in qjs_type_name */
static int jsvalue_get_type(pTHX_ perl_qjs_s *pqjs, JSValue val);

static const char *qjs_type_name(pTHX_ perl_qjs_s *pqjs, JSValue val, int is_none) {
    if (is_none) {
        return "none";
    }
    int type = jsvalue_get_type(aTHX_ pqjs, val);
    switch (type) {
        case DUK_TYPE_UNDEFINED: return "undefined";
        case DUK_TYPE_NULL: return "null";
        case DUK_TYPE_BOOLEAN: return "boolean";
        case DUK_TYPE_NUMBER: return "number";
        case DUK_TYPE_STRING: return "string";
        case DUK_TYPE_OBJECT: return "object";
        case DUK_TYPE_BUFFER: return "buffer";
        case DUK_TYPE_POINTER: return "pointer";
        case DUK_TYPE_LIGHTFUNC: return "lightfunc";
        default: return "none";
    }
}

static char *qjs_to_cstring(pTHX_ perl_qjs_s *pqjs, JSValueConst val, size_t *out_len, int safe, int normalize_func) {
    size_t len = 0;
    const char *str = JS_ToCStringLen(pqjs->ctx, &len, val);
    if (!str) {
        if (!safe) {
            return NULL;
        }
        JSValue exc = JS_GetException(pqjs->ctx);
        str = JS_ToCStringLen(pqjs->ctx, &len, exc);
        if (!str) {
            JS_FreeValue(pqjs->ctx, exc);
            return qjs_copy_string("Error", 5);
        }
        char *out = qjs_copy_string(str, len);
        JS_FreeCString(pqjs->ctx, str);
        JS_FreeValue(pqjs->ctx, exc);
        if (out_len) {
            *out_len = len;
        }
        char *norm = normalize_error_string(out, len, out_len);
        if (norm) {
            Safefree(out);
            out = norm;
        }
        return out;
    }

    if (normalize_func && JS_IsFunction(pqjs->ctx, val)) {
        char *out = normalize_function_string(str, len, out_len);
        JS_FreeCString(pqjs->ctx, str);
        return out;
    }

    char *out = qjs_copy_string(str, len);
    JS_FreeCString(pqjs->ctx, str);
    if (out_len) {
        *out_len = len;
    }
    if (JS_IsError(pqjs->ctx, val)) {
        char *norm = normalize_error_string(out, len, out_len);
        if (norm) {
            Safefree(out);
            out = norm;
        }
    }
    return out;
}

static void qjs_adjust_stack_rets(pTHX_ perl_qjs_s *pqjs, int base, int ret_count) {
    int top = pqjs->stack_size;
    int total = top - base;
    if (ret_count < 0) {
        ret_count = 0;
    }
    if (ret_count > total) {
        ret_count = total;
    }
    if (ret_count < total) {
        int src_start = top - ret_count;
        if (ret_count > 0 && src_start != base) {
            for (int i = 0; i < ret_count; i++) {
                pqjs->stack[base + i] = pqjs->stack[src_start + i];
            }
        }
        for (int i = base; i < top - ret_count; i++) {
            JS_FreeValue(pqjs->ctx, pqjs->stack[i]);
        }
    }
    pqjs->stack_size = base + ret_count;
}

static void qjs_throw_type_error(pTHX_ perl_qjs_s *pqjs, const char *msg) {
    JS_ThrowTypeError(pqjs->ctx, "%s", msg);
    pqjs->exception_thrown = 1;
    croak(QJS_THROW_MARKER);
}

static JSValue qjs_throw_error(JSContext *ctx, const char *msg) {
    JSValue err = JS_NewError(ctx);
    if (JS_IsException(err)) {
        return err;
    }
    JS_DefinePropertyValueStr(
        ctx,
        err,
        "message",
        JS_NewString(ctx, msg),
        JS_PROP_WRITABLE | JS_PROP_CONFIGURABLE
    );
    return JS_Throw(ctx, err);
}

static JSValue qjs_duktape_pointer(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    dTHX;
    (void)this_val;
    perl_qjs_s *pqjs = (perl_qjs_s*) JS_GetContextOpaque(ctx);
    if (argc > 0) {
        JSValueConst arg = argv[0];
        if (qjs_is_pointer_obj(aTHX_ pqjs, arg)) {
            return JS_DupValue(ctx, arg);
        }
        if (JS_VALUE_GET_TAG(arg) == JS_TAG_OBJECT) {
            JSValue obj = JS_NewObject(ctx);
            JS_DefinePropertyValueStr(ctx, obj, "__qjs_pointer_object",
                                      JS_DupValue(ctx, arg),
                                      JS_PROP_CONFIGURABLE | JS_PROP_WRITABLE);
            return obj;
        }
    }

    int64_t i = 0;
    if (argc > 0) {
        JS_ToInt64(ctx, &i, argv[0]);
    }
    JSValue obj = JS_NewObject(ctx);
    JS_DefinePropertyValueStr(ctx, obj, "__qjs_pointer_value",
                              JS_NewInt64(ctx, i),
                              JS_PROP_CONFIGURABLE | JS_PROP_WRITABLE);
    return obj;
}

static int register_callback_data(pTHX_ perl_qjs_s *pqjs, perl_callback_data *cb_data) {
    if (pqjs->callback_index_len >= pqjs->callback_index_cap) {
        int new_cap = pqjs->callback_index_cap ? pqjs->callback_index_cap * 2 : 8;
        if (pqjs->callback_index) {
            Renew(pqjs->callback_index, new_cap, perl_callback_data *);
        } else {
            Newxz(pqjs->callback_index, new_cap, perl_callback_data *);
        }
        pqjs->callback_index_cap = new_cap;
    }
    int id = pqjs->callback_index_len++;
    pqjs->callback_index[id] = cb_data;
    return id;
}

/* Helper: Convert JSValue to Perl SV */
static SV* jsvalue_to_sv(pTHX_ perl_qjs_s *pqjs, JSValue val);

/* Forward declaration for sv_to_jsvalue */
static JSValue sv_to_jsvalue(pTHX_ perl_qjs_s *pqjs, SV *sv);

struct qjs_jsfunc_wrap {
    perl_qjs_s *pqjs;
    JSValue func;
    struct qjs_jsfunc_wrap *next;
};

static int qjs_jsfunc_wrap_free(pTHX_ SV *sv, MAGIC *mg) {
    qjs_jsfunc_wrap *wrap = (qjs_jsfunc_wrap*)mg->mg_ptr;
    (void)sv;
    if (wrap) {
        if (wrap->pqjs) {
            qjs_jsfunc_wrap **cur = &wrap->pqjs->jsfunc_wrappers;
            while (*cur) {
                if (*cur == wrap) {
                    *cur = wrap->next;
                    break;
                }
                cur = &(*cur)->next;
            }
            JS_FreeValue(wrap->pqjs->ctx, wrap->func);
        }
        Safefree(wrap);
    }
    return 0;
}

static MGVTBL qjs_jsfunc_wrap_vtbl = {
    0, 0, 0, 0, qjs_jsfunc_wrap_free, 0, 0, 0
};

static XS(qjs_jsfunc_call) {
    dXSARGS;
    qjs_jsfunc_wrap *wrap = (qjs_jsfunc_wrap*)CvXSUBANY(cv).any_ptr;
    if (!wrap || !wrap->pqjs) {
        croak("Invalid JavaScript function wrapper");
    }
    perl_qjs_s *pqjs = wrap->pqjs;
    JSContext *ctx = pqjs->ctx;

    int argc = (int)items;
    JSValue *args = NULL;
    if (argc > 0) {
        Newxz(args, argc, JSValue);
        for (int i = 0; i < argc; i++) {
            args[i] = sv_to_jsvalue(aTHX_ pqjs, ST(i));
        }
    }

    JSValue this_val = JS_UNDEFINED;
    if (!JS_IsUndefined(pqjs->current_this)) {
        this_val = pqjs->current_this;
    }

    JSValue result = JS_Call(ctx, wrap->func, this_val, argc, args);

    if (args) {
        for (int i = 0; i < argc; i++) {
            JS_FreeValue(ctx, args[i]);
        }
        Safefree(args);
    }

    if (JS_IsException(result)) {
        JSValue exc = JS_GetException(ctx);
        if (pqjs->callback_depth > 0) {
            JS_Throw(ctx, exc);
            pqjs->exception_thrown = 1;
            croak(QJS_THROW_MARKER);
        } else {
            size_t len = 0;
            char *msg = qjs_to_cstring(aTHX_ pqjs, exc, &len, 1, 0);
            JS_FreeValue(ctx, exc);
            if (!msg) {
                croak("JavaScript exception");
            }
            croak("%s", msg);
        }
    }

    SV *ret = jsvalue_to_sv(aTHX_ pqjs, result);
    JS_FreeValue(ctx, result);
    ST(0) = sv_2mortal(ret);
    XSRETURN(1);
}

static SV *qjs_wrap_js_function(pTHX_ perl_qjs_s *pqjs, JSValueConst func) {
    qjs_jsfunc_wrap *wrap;
    Newxz(wrap, 1, qjs_jsfunc_wrap);
    wrap->pqjs = pqjs;
    wrap->func = JS_DupValue(pqjs->ctx, func);
    wrap->next = pqjs->jsfunc_wrappers;
    pqjs->jsfunc_wrappers = wrap;

    CV *cv = newXS(NULL, qjs_jsfunc_call, __FILE__);
    CvXSUBANY(cv).any_ptr = wrap;
    sv_magicext((SV *)cv, NULL, PERL_MAGIC_ext, &qjs_jsfunc_wrap_vtbl,
                (char *)wrap, 0);

    return newRV_noinc((SV *)cv);
}

static JSValue perl_callback_dispatch(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv, perl_callback_data *cb_data) {
    dTHX;
    perl_qjs_s *pqjs = (perl_qjs_s*) JS_GetContextOpaque(ctx);
    SV *cb_sv = cb_data ? cb_data->cb : NULL;
    if (!cb_sv) {
        return JS_ThrowInternalError(ctx, "Missing Perl callback");
    }

    JSValue prev_function = pqjs->current_function;
    JSValue prev_this = pqjs->current_this;
    if (!JS_IsUndefined(cb_data->func)) {
        pqjs->current_function = JS_DupValue(ctx, cb_data->func);
    } else {
        pqjs->current_function = JS_UNDEFINED;
    }
    pqjs->current_this = JS_DupValue(ctx, this_val);

    int base = pqjs->stack_size;
    for (int i = 0; i < argc; i++) {
        stack_push(aTHX_ pqjs, JS_DupValue(ctx, argv[i]));
    }
    if (cb_data->nargs >= 0 && argc < cb_data->nargs) {
        for (int i = argc; i < cb_data->nargs; i++) {
            stack_push(aTHX_ pqjs, JS_UNDEFINED);
        }
    }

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
    pqjs->callback_depth++;
    int count = call_sv(cb_sv, G_SCALAR | G_EVAL);

    SPAGAIN;

    JSValue result = JS_UNDEFINED;
    int ret_count = 0;
    int have_ret = 0;
    int threw = pqjs->exception_thrown;
    if (threw) {
        pqjs->exception_thrown = 0;
        sv_setsv(ERRSV, &PL_sv_undef);
        result = JS_EXCEPTION;
    } else if (SvTRUE(ERRSV)) {
        /* Error occurred */
        result = qjs_throw_error(ctx, SvPV_nolen(ERRSV));
    } else if (count > 0) {
        /* Convert return value to JS */
        SV *ret = POPs;
        if (cb_data->return_count) {
            ret_count = SvOK(ret) ? (int)SvIV(ret) : 0;
            have_ret = 1;
        } else {
            result = sv_to_jsvalue(aTHX_ pqjs, ret);
        }
    }

    if (cb_data->return_count && !SvTRUE(ERRSV) && !threw) {
        if (!have_ret) {
            ret_count = 0;
        }
        if (ret_count < 0) {
            if (pqjs->stack_size > base) {
                JSValue exc = pqjs->stack[pqjs->stack_size - 1];
                result = JS_Throw(ctx, JS_DupValue(ctx, exc));
            } else {
                result = JS_ThrowInternalError(ctx, "Callback error");
            }
        } else if (ret_count == 0) {
            result = JS_UNDEFINED;
        } else if (pqjs->stack_size >= base + ret_count) {
            JSValue ret_val = pqjs->stack[pqjs->stack_size - 1];
            result = JS_DupValue(ctx, ret_val);
        } else {
            result = JS_UNDEFINED;
        }
    }

    while (pqjs->stack_size > base) {
        JS_FreeValue(ctx, pqjs->stack[--pqjs->stack_size]);
    }

    if (!JS_IsUndefined(pqjs->current_this)) {
        JS_FreeValue(ctx, pqjs->current_this);
    }
    pqjs->current_this = prev_this;

    if (!JS_IsUndefined(pqjs->current_function)) {
        JS_FreeValue(ctx, pqjs->current_function);
    }
    pqjs->current_function = prev_function;

    if (pqjs->callback_depth > 0) {
        pqjs->callback_depth--;
    }

    PUTBACK;
    FREETMPS;
    LEAVE;

    return result;
}

/* Callback handler for Perl functions called from JavaScript */
static JSValue perl_callback_handler(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv, int magic, JSValue *func_data) {
    dTHX;
    (void)magic;
    perl_callback_data *cb_data = (perl_callback_data*) JS_VALUE_GET_PTR(func_data[0]);
    if (!cb_data || !cb_data->cb) {
        return JS_ThrowInternalError(ctx, "Missing Perl callback");
    }
    return perl_callback_dispatch(ctx, this_val, argc, argv, cb_data);
}

static JSValue perl_callback_handler_magic(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv, int magic) {
    dTHX;
    perl_qjs_s *pqjs = (perl_qjs_s*) JS_GetContextOpaque(ctx);
    if (!pqjs || magic < 0 || magic >= pqjs->callback_index_len) {
        return JS_ThrowInternalError(ctx, "Missing Perl callback");
    }
    perl_callback_data *cb_data = pqjs->callback_index[magic];
    if (!cb_data || !cb_data->cb) {
        return JS_ThrowInternalError(ctx, "Missing Perl callback");
    }
    return perl_callback_dispatch(ctx, this_val, argc, argv, cb_data);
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

        if (SvOBJECT(rv)) {
            if (sv_derived_from(sv, "QuickJS::NULL")) {
                return JS_NULL;
            }

            if (sv_derived_from(sv, "QuickJS::Pointer")) {
                void *ptr = (void *)SvIV(rv);
                JSValue obj = JS_NewObject(pqjs->ctx);
                JS_DefinePropertyValueStr(
                    pqjs->ctx,
                    obj,
                    "__qjs_pointer_value",
                    JS_NewInt64(pqjs->ctx, (int64_t)ptr),
                    JS_PROP_CONFIGURABLE | JS_PROP_WRITABLE
                );
                return obj;
            }

            if (sv_derived_from(sv, "QuickJS::Buffer")) {
                STRLEN len = 0;
                const char *bytes = NULL;
                if (SvOK(rv)) {
                    bytes = SvPVbyte(rv, len);
                }

                const uint8_t *data = bytes ? (const uint8_t *)bytes : (const uint8_t *)"";
                JSValue buf = JS_NewArrayBufferCopy(pqjs->ctx, data, len);
                if (JS_IsException(buf)) {
                    return JS_UNDEFINED;
                }

                JSValue global = JS_GetGlobalObject(pqjs->ctx);
                JSValue ctor = JS_GetPropertyStr(pqjs->ctx, global, "Uint8Array");
                JSValue arg = JS_DupValue(pqjs->ctx, buf);
                JSValue typed = JS_CallConstructor(pqjs->ctx, ctor, 1, &arg);
                JS_FreeValue(pqjs->ctx, arg);
                JS_FreeValue(pqjs->ctx, ctor);
                JS_FreeValue(pqjs->ctx, global);

                if (JS_IsException(typed)) {
                    JSValue exc = JS_GetException(pqjs->ctx);
                    JS_FreeValue(pqjs->ctx, exc);
                    JS_FreeValue(pqjs->ctx, buf);
                    return JS_UNDEFINED;
                }
                JS_FreeValue(pqjs->ctx, buf);
                return typed;
            }

            if (sv_derived_from(sv, "QuickJS::Object")) {
                if (SvTYPE(rv) == SVt_PVHV) {
                    SV **sv_heapptr = hv_fetch((HV *)rv, "heapptr", 7, 0);
                    if (sv_heapptr && SvOK(*sv_heapptr)) {
                        void *ptr = INT2PTR(void *, SvIV(*sv_heapptr));
                        JSValue obj = JS_MKPTR(JS_TAG_OBJECT, ptr);
                        return JS_DupValue(pqjs->ctx, obj);
                    }
                }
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
            perl_callback_data *cb_data;
            Newxz(cb_data, 1, perl_callback_data);
            cb_data->cb = sv;
            cb_data->func = JS_UNDEFINED;
            cb_data->return_count = 0;
            cb_data->nargs = -1;
            cb_data->next = pqjs->callback_data;
            pqjs->callback_data = cb_data;

            int id = register_callback_data(aTHX_ pqjs, cb_data);
            JSValue func = JS_NewCFunctionMagic(
                pqjs->ctx,
                perl_callback_handler_magic,
                "",
                0,
                JS_CFUNC_constructor_or_func_magic,
                id
            );
            cb_data->func = JS_DupValue(pqjs->ctx, func);
            return func;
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

        case JS_TAG_NULL: {
            SV *sv = newSVpv("", 0);
            SV *rv = newRV_noinc(sv);
            return sv_bless(rv, gv_stashpv("QuickJS::NULL", GV_ADD));
        }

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
            if (JS_IsFunction(pqjs->ctx, val)) {
                return qjs_wrap_js_function(aTHX_ pqjs, val);
            }

            if (qjs_is_pointer_obj(aTHX_ pqjs, val)) {
                void *ptr = qjs_get_pointer(aTHX_ pqjs, val);
                SV *sv = newSViv(PTR2IV(ptr));
                SV *rv = newRV_noinc(sv);
                return sv_bless(rv, gv_stashpv("QuickJS::Pointer", GV_ADD));
            }

            if (qjs_is_buffer_obj(aTHX_ pqjs, val)) {
                size_t sz = 0;
                uint8_t *ptr = JS_GetArrayBuffer(pqjs->ctx, &sz, val);
                if (!ptr) {
                    size_t offset = 0;
                    size_t length = 0;
                    size_t bpe = 0;
                    JSValue buf = JS_GetTypedArrayBuffer(pqjs->ctx, val, &offset, &length, &bpe);
                    if (JS_IsException(buf)) {
                        JSValue exc = JS_GetException(pqjs->ctx);
                        JS_FreeValue(pqjs->ctx, exc);
                        return &PL_sv_undef;
                    }
                    ptr = JS_GetArrayBuffer(pqjs->ctx, &sz, buf);
                    sz = length * bpe;
                    if (ptr) {
                        ptr += offset;
                    }
                    JS_FreeValue(pqjs->ctx, buf);
                }
                if (!ptr) {
                    return &PL_sv_undef;
                }
                return newSVpvn((const char *)ptr, sz);
            }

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
        case JS_TAG_OBJECT:
            if (qjs_is_pointer_obj(aTHX_ pqjs, val)) {
                return DUK_TYPE_POINTER;
            }
            if (qjs_is_buffer_obj(aTHX_ pqjs, val)) {
                return DUK_TYPE_BUFFER;
            }
            return DUK_TYPE_OBJECT;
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
        pqjs->current_this = JS_UNDEFINED;
        pqjs->exception_thrown = 0;
        pqjs->callback_depth = 0;
        pqjs->callback_data = NULL;
        pqjs->jsfunc_wrappers = NULL;
        pqjs->callback_index = NULL;
        pqjs->callback_index_len = 0;
        pqjs->callback_index_cap = 0;

        /* Set context opaque so callbacks can find pqjs */
        JS_SetContextOpaque(pqjs->ctx, pqjs);

        JSValue global = JS_GetGlobalObject(pqjs->ctx);
        JSValue duktape = JS_NewObject(pqjs->ctx);
        if (!JS_IsException(duktape)) {
            JSValue ptr_func = JS_NewCFunction(pqjs->ctx, qjs_duktape_pointer, "Pointer", 1);
            JS_SetPropertyStr(pqjs->ctx, duktape, "Pointer", ptr_func);
            JS_SetPropertyStr(pqjs->ctx, global, "Duktape", duktape);
        } else {
            JS_FreeValue(pqjs->ctx, duktape);
        }
        JS_FreeValue(pqjs->ctx, global);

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

        if (!JS_IsUndefined(pqjs->current_function)) {
            JS_FreeValue(pqjs->ctx, pqjs->current_function);
        }

        if (!JS_IsUndefined(pqjs->current_this)) {
            JS_FreeValue(pqjs->ctx, pqjs->current_this);
        }

        perl_callback_data *cb_data = pqjs->callback_data;
        while (cb_data) {
            perl_callback_data *next = cb_data->next;
            if (!JS_IsUndefined(cb_data->func)) {
                JS_FreeValue(pqjs->ctx, cb_data->func);
            }
            Safefree(cb_data);
            cb_data = next;
        }

        qjs_jsfunc_wrap *wrap = pqjs->jsfunc_wrappers;
        while (wrap) {
            qjs_jsfunc_wrap *next = wrap->next;
            if (wrap->pqjs) {
                JS_FreeValue(pqjs->ctx, wrap->func);
                wrap->func = JS_UNDEFINED;
                wrap->pqjs = NULL;
            }
            wrap = next;
        }
        pqjs->jsfunc_wrappers = NULL;

        if (pqjs->callback_index) {
            Safefree(pqjs->callback_index);
        }
        pqjs->callback_index = NULL;
        pqjs->callback_index_len = 0;
        pqjs->callback_index_cap = 0;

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
        perl_callback_data *cb_data;
        Newxz(cb_data, 1, perl_callback_data);
        cb_data->cb = cb;
        cb_data->func = JS_UNDEFINED;
        cb_data->return_count = 1;
        cb_data->nargs = nargs;
        cb_data->next = pqjs->callback_data;
        pqjs->callback_data = cb_data;

        int id = register_callback_data(aTHX_ pqjs, cb_data);
        int length = (nargs < 0) ? 0 : nargs;
        JSValue func = JS_NewCFunctionMagic(
            pqjs->ctx,
            perl_callback_handler_magic,
            "",
            length,
            JS_CFUNC_constructor_or_func_magic,
            id
        );

        cb_data->func = JS_DupValue(pqjs->ctx, func);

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

void
set_top(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        if (idx < 0) {
            idx = pqjs->stack_size + idx;
            if (idx < 0) {
                idx = 0;
            }
        }
        if (idx < pqjs->stack_size) {
            while (pqjs->stack_size > idx) {
                JS_FreeValue(pqjs->ctx, pqjs->stack[--pqjs->stack_size]);
            }
        } else if (idx > pqjs->stack_size) {
            while (pqjs->stack_size < idx) {
                stack_push(aTHX_ pqjs, JS_UNDEFINED);
            }
        }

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
        size_t len = 0;
        char *out = qjs_to_cstring(aTHX_ pqjs, val, &len, 0, 0);
        if (!out) {
            out = qjs_copy_string("", 0);
        }
        RETVAL = out;
    OUTPUT:
        RETVAL
    CLEANUP:
        Safefree(out);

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

const char *
require_string(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        int norm = normalize_index(aTHX_ pqjs, idx);
        if (norm < 0 || norm >= pqjs->stack_size) {
            char msg[128];
            snprintf(msg, sizeof(msg), "string required, found none (stack index %d)", idx);
            qjs_throw_type_error(aTHX_ pqjs, msg);
        }
        JSValue val = pqjs->stack[norm];
        if (!JS_IsString(val)) {
            const char *type = qjs_type_name(aTHX_ pqjs, val, 0);
            char msg[128];
            snprintf(msg, sizeof(msg), "string required, found %s (stack index %d)", type, idx);
            qjs_throw_type_error(aTHX_ pqjs, msg);
        }
        size_t len = 0;
        char *out = qjs_to_cstring(aTHX_ pqjs, val, &len, 0, 0);
        if (!out) {
            out = qjs_copy_string("", 0);
        }
        RETVAL = out;
    OUTPUT:
        RETVAL
    CLEANUP:
        Safefree(out);

const char *
require_lstring(self, idx, out_len)
    SV *self
    int idx
    size_t &out_len
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        int norm = normalize_index(aTHX_ pqjs, idx);
        if (norm < 0 || norm >= pqjs->stack_size) {
            char msg[128];
            snprintf(msg, sizeof(msg), "string required, found none (stack index %d)", idx);
            qjs_throw_type_error(aTHX_ pqjs, msg);
        }
        JSValue val = pqjs->stack[norm];
        if (!JS_IsString(val)) {
            const char *type = qjs_type_name(aTHX_ pqjs, val, 0);
            char msg[128];
            snprintf(msg, sizeof(msg), "string required, found %s (stack index %d)", type, idx);
            qjs_throw_type_error(aTHX_ pqjs, msg);
        }
        char *out = qjs_to_cstring(aTHX_ pqjs, val, &out_len, 0, 0);
        if (!out) {
            out = qjs_copy_string("", 0);
            out_len = 0;
        }
        RETVAL = out;
    OUTPUT:
        RETVAL
        out_len
    CLEANUP:
        Safefree(out);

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
require_int(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        int norm = normalize_index(aTHX_ pqjs, idx);
        if (norm < 0 || norm >= pqjs->stack_size) {
            char msg[128];
            snprintf(msg, sizeof(msg), "int required, found none (stack index %d)", idx);
            qjs_throw_type_error(aTHX_ pqjs, msg);
        }
        JSValue val = pqjs->stack[norm];
        int32_t i = 0;
        if (JS_ToInt32(pqjs->ctx, &i, val) < 0) {
            const char *type = qjs_type_name(aTHX_ pqjs, val, 0);
            char msg[128];
            snprintf(msg, sizeof(msg), "int required, found %s (stack index %d)", type, idx);
            qjs_throw_type_error(aTHX_ pqjs, msg);
        }
        RETVAL = i;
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
            int obj_idx = normalize_index(aTHX_ pqjs, idx);
            JSValue val = pqjs->stack[--pqjs->stack_size];
            if (obj_idx < 0 || obj_idx >= pqjs->stack_size) {
                JS_FreeValue(pqjs->ctx, val);
                RETVAL = 0;
            } else {
                JSValue obj = pqjs->stack[obj_idx];
                int ret = JS_SetPropertyStr(pqjs->ctx, obj, key, val);
                RETVAL = (ret >= 0);
            }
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
            int obj_idx = normalize_index(aTHX_ pqjs, idx);
            JSValue val = pqjs->stack[--pqjs->stack_size];
            JSValue key = pqjs->stack[--pqjs->stack_size];
            if (obj_idx < 0 || obj_idx >= pqjs->stack_size) {
                JS_FreeValue(pqjs->ctx, key);
                JS_FreeValue(pqjs->ctx, val);
                RETVAL = 0;
            } else {
                JSValue obj = pqjs->stack[obj_idx];
                const char *key_str = JS_ToCString(pqjs->ctx, key);
                int ret = JS_SetPropertyStr(pqjs->ctx, obj, key_str, val);
                JS_FreeCString(pqjs->ctx, key_str);
                JS_FreeValue(pqjs->ctx, key);

                RETVAL = (ret >= 0);
            }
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
            int norm_idx = normalize_index(aTHX_ pqjs, obj_idx);
            JSValue val = pqjs->stack[--pqjs->stack_size];
            if (norm_idx < 0 || norm_idx >= pqjs->stack_size) {
                JS_FreeValue(pqjs->ctx, val);
                RETVAL = 0;
            } else {
                JSValue obj = pqjs->stack[norm_idx];
                int ret = JS_SetPropertyUint32(pqjs->ctx, obj, arr_idx, val);
                RETVAL = (ret >= 0);
            }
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
            int obj_idx = normalize_index(aTHX_ pqjs, idx);
            JSValue key = pqjs->stack[--pqjs->stack_size];
            if (obj_idx < 0 || obj_idx >= pqjs->stack_size) {
                JS_FreeValue(pqjs->ctx, key);
                RETVAL = 0;
            } else {
                JSValue obj = pqjs->stack[obj_idx];

                JSAtom atom = JS_ValueToAtom(pqjs->ctx, key);
                int ret = JS_DeleteProperty(pqjs->ctx, obj, atom, 0);
                JS_FreeAtom(pqjs->ctx, atom);
                JS_FreeValue(pqjs->ctx, key);

                RETVAL = (ret >= 0);
            }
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
            JSValue exc = JS_GetException(pqjs->ctx);
            JS_FreeValue(pqjs->ctx, val);
            stack_push(aTHX_ pqjs, exc);
            size_t len = 0;
            char *msg = qjs_to_cstring(aTHX_ pqjs, exc, &len, 1, 1);
            if (!msg) {
                croak("JavaScript error");
            }
            croak("%s", msg);
        } else {
            stack_push(aTHX_ pqjs, val);
            RETVAL = 0;
        }
    OUTPUT:
        RETVAL

void
eval_string_noresult(self, code)
    SV *self
    const char *code
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = JS_Eval(pqjs->ctx, code, strlen(code), "<eval>", JS_EVAL_TYPE_GLOBAL);
        if (JS_IsException(val)) {
            JSValue exc = JS_GetException(pqjs->ctx);
            JS_FreeValue(pqjs->ctx, val);
            stack_push(aTHX_ pqjs, exc);
            pqjs->exception_thrown = 1;
            croak(QJS_THROW_MARKER);
        } else {
            JS_FreeValue(pqjs->ctx, val);
        }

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
            RETVAL = 1;
        } else {
            stack_push(aTHX_ pqjs, val);
            RETVAL = 0;
        }
    OUTPUT:
        RETVAL

int
peval_string_noresult(self, code)
    SV *self
    const char *code
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = JS_Eval(pqjs->ctx, code, strlen(code), "<eval>", JS_EVAL_TYPE_GLOBAL);
        if (JS_IsException(val)) {
            JSValue exc = JS_GetException(pqjs->ctx);
            JS_FreeValue(pqjs->ctx, val);
            JS_FreeValue(pqjs->ctx, exc);
            RETVAL = 1;
        } else {
            JS_FreeValue(pqjs->ctx, val);
            RETVAL = 0;
        }
    OUTPUT:
        RETVAL

int
eval_lstring(self, code, len)
    SV *self
    const char *code
    size_t len
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        char *buf;
        Newx(buf, len + 1, char);
        memcpy(buf, code, len);
        buf[len] = '\0';
        JSValue val = JS_Eval(pqjs->ctx, buf, len, "<eval>", JS_EVAL_TYPE_GLOBAL);
        Safefree(buf);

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
peval_lstring(self, code, len)
    SV *self
    const char *code
    size_t len
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        char *buf;
        Newx(buf, len + 1, char);
        memcpy(buf, code, len);
        buf[len] = '\0';
        JSValue val = JS_Eval(pqjs->ctx, buf, len, "<eval>", JS_EVAL_TYPE_GLOBAL);
        Safefree(buf);

        if (JS_IsException(val)) {
            JSValue exc = JS_GetException(pqjs->ctx);
            JS_FreeValue(pqjs->ctx, val);
            stack_push(aTHX_ pqjs, exc);
            RETVAL = 1;
        } else {
            stack_push(aTHX_ pqjs, val);
            RETVAL = 0;
        }
    OUTPUT:
        RETVAL

void
eval_lstring_noresult(self, code, len)
    SV *self
    const char *code
    size_t len
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        char *buf;
        Newx(buf, len + 1, char);
        memcpy(buf, code, len);
        buf[len] = '\0';
        JSValue val = JS_Eval(pqjs->ctx, buf, len, "<eval>", JS_EVAL_TYPE_GLOBAL);
        Safefree(buf);

        if (JS_IsException(val)) {
            JSValue exc = JS_GetException(pqjs->ctx);
            JS_FreeValue(pqjs->ctx, val);
            stack_push(aTHX_ pqjs, exc);
            pqjs->exception_thrown = 1;
            croak(QJS_THROW_MARKER);
        } else {
            JS_FreeValue(pqjs->ctx, val);
        }

int
peval_lstring_noresult(self, code, len)
    SV *self
    const char *code
    size_t len
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        char *buf;
        Newx(buf, len + 1, char);
        memcpy(buf, code, len);
        buf[len] = '\0';
        JSValue val = JS_Eval(pqjs->ctx, buf, len, "<eval>", JS_EVAL_TYPE_GLOBAL);
        Safefree(buf);

        if (JS_IsException(val)) {
            JSValue exc = JS_GetException(pqjs->ctx);
            JS_FreeValue(pqjs->ctx, val);
            JS_FreeValue(pqjs->ctx, exc);
            RETVAL = 1;
        } else {
            JS_FreeValue(pqjs->ctx, val);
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
                JSValue exc = JS_GetException(pqjs->ctx);
                JS_FreeValue(pqjs->ctx, result);
                stack_push(aTHX_ pqjs, exc);
                size_t len = 0;
                char *msg = qjs_to_cstring(aTHX_ pqjs, exc, &len, 1, 1);
                if (!msg) {
                    croak("uncaught");
                }
                croak("uncaught %s", msg);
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
                RETVAL = 1;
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
            int base = pqjs->stack_size - (nargs + 1);
            JSValue func = JS_DupValue(pqjs->ctx, pqjs->stack[base]);
            JSValue *args = NULL;
            if (nargs > 0) {
                Newxz(args, nargs, JSValue);
                for (int i = 0; i < nargs; i++) {
                    args[i] = JS_DupValue(pqjs->ctx, pqjs->stack[base + 1 + i]);
                }
            }

            for (int i = 0; i < nargs + 1; i++) {
                JS_FreeValue(pqjs->ctx, pqjs->stack[base + i]);
            }
            pqjs->stack_size = base;

            JSValue result = JS_Call(pqjs->ctx, func, JS_UNDEFINED, nargs, args);

            JS_FreeValue(pqjs->ctx, func);
            for (int i = 0; i < nargs; i++) {
                JS_FreeValue(pqjs->ctx, args[i]);
            }
            Safefree(args);

            if (JS_IsException(result)) {
                JSValue exc = JS_GetException(pqjs->ctx);
                JS_FreeValue(pqjs->ctx, result);
                stack_push(aTHX_ pqjs, exc);
                size_t len = 0;
                char *msg = qjs_to_cstring(aTHX_ pqjs, exc, &len, 1, 1);
                if (!msg) {
                    croak("uncaught");
                }
                croak("uncaught %s", msg);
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
            int base = pqjs->stack_size - (nargs + 1);
            JSValue func = JS_DupValue(pqjs->ctx, pqjs->stack[base]);
            JSValue *args = NULL;
            if (nargs > 0) {
                Newxz(args, nargs, JSValue);
                for (int i = 0; i < nargs; i++) {
                    args[i] = JS_DupValue(pqjs->ctx, pqjs->stack[base + 1 + i]);
                }
            }

            for (int i = 0; i < nargs + 1; i++) {
                JS_FreeValue(pqjs->ctx, pqjs->stack[base + i]);
            }
            pqjs->stack_size = base;

            JSValue result = JS_Call(pqjs->ctx, func, JS_UNDEFINED, nargs, args);

            JS_FreeValue(pqjs->ctx, func);
            for (int i = 0; i < nargs; i++) {
                JS_FreeValue(pqjs->ctx, args[i]);
            }
            Safefree(args);

            if (JS_IsException(result)) {
                JSValue exc = JS_GetException(pqjs->ctx);
                JS_FreeValue(pqjs->ctx, result);
                stack_push(aTHX_ pqjs, exc);
                RETVAL = 1;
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
            int base = pqjs->stack_size - (nargs + 2);
            JSValue obj = JS_DupValue(pqjs->ctx, pqjs->stack[base]);
            JSValue method = JS_DupValue(pqjs->ctx, pqjs->stack[base + 1]);
            JSValue *args = NULL;
            if (nargs > 0) {
                Newxz(args, nargs, JSValue);
                for (int i = 0; i < nargs; i++) {
                    args[i] = JS_DupValue(pqjs->ctx, pqjs->stack[base + 2 + i]);
                }
            }

            for (int i = 0; i < nargs + 2; i++) {
                JS_FreeValue(pqjs->ctx, pqjs->stack[base + i]);
            }
            pqjs->stack_size = base;

            JSValue result = JS_Call(pqjs->ctx, method, obj, nargs, args);

            JS_FreeValue(pqjs->ctx, method);
            JS_FreeValue(pqjs->ctx, obj);
            for (int i = 0; i < nargs; i++) {
                JS_FreeValue(pqjs->ctx, args[i]);
            }
            Safefree(args);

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
            int base = pqjs->stack_size - (nargs + 2);
            JSValue obj = JS_DupValue(pqjs->ctx, pqjs->stack[base]);
            JSValue method = JS_DupValue(pqjs->ctx, pqjs->stack[base + 1]);
            JSValue *args = NULL;
            if (nargs > 0) {
                Newxz(args, nargs, JSValue);
                for (int i = 0; i < nargs; i++) {
                    args[i] = JS_DupValue(pqjs->ctx, pqjs->stack[base + 2 + i]);
                }
            }

            for (int i = 0; i < nargs + 2; i++) {
                JS_FreeValue(pqjs->ctx, pqjs->stack[base + i]);
            }
            pqjs->stack_size = base;

            JSValue result = JS_Call(pqjs->ctx, method, obj, nargs, args);

            JS_FreeValue(pqjs->ctx, method);
            JS_FreeValue(pqjs->ctx, obj);
            for (int i = 0; i < nargs; i++) {
                JS_FreeValue(pqjs->ctx, args[i]);
            }
            Safefree(args);

            if (JS_IsException(result)) {
                JSValue exc = JS_GetException(pqjs->ctx);
                JS_FreeValue(pqjs->ctx, result);
                stack_push(aTHX_ pqjs, exc);
                RETVAL = 1;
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
            int base = pqjs->stack_size - (nargs + 1);
            JSValue constructor = JS_DupValue(pqjs->ctx, pqjs->stack[base]);
            JSValue *args = NULL;
            if (nargs > 0) {
                Newxz(args, nargs, JSValue);
                for (int i = 0; i < nargs; i++) {
                    args[i] = JS_DupValue(pqjs->ctx, pqjs->stack[base + 1 + i]);
                }
            }

            for (int i = 0; i < nargs + 1; i++) {
                JS_FreeValue(pqjs->ctx, pqjs->stack[base + i]);
            }
            pqjs->stack_size = base;

            JSValue result = JS_CallConstructor(pqjs->ctx, constructor, nargs, args);

            JS_FreeValue(pqjs->ctx, constructor);
            for (int i = 0; i < nargs; i++) {
                JS_FreeValue(pqjs->ctx, args[i]);
            }
            Safefree(args);

            if (JS_IsException(result)) {
                JSValue exc = JS_GetException(pqjs->ctx);
                JS_FreeValue(pqjs->ctx, result);
                stack_push(aTHX_ pqjs, exc);
                RETVAL = 1;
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
        size_t len = 0;
        char *out = qjs_to_cstring(aTHX_ pqjs, val, &len, 1, 1);
        if (!out) {
            out = qjs_copy_string("", 0);
        }
        RETVAL = out;
    OUTPUT:
        RETVAL
    CLEANUP:
        Safefree(out);

const char *
to_string(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        size_t len = 0;
        char *out = qjs_to_cstring(aTHX_ pqjs, val, &len, 1, 1);
        if (!out) {
            out = qjs_copy_string("", 0);
        }
        RETVAL = out;
    OUTPUT:
        RETVAL
    CLEANUP:
        Safefree(out);

const char *
safe_to_lstring(self, idx, out_len)
    SV *self
    int idx
    size_t &out_len
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        char *out = qjs_to_cstring(aTHX_ pqjs, val, &out_len, 1, 1);
        if (!out) {
            out = qjs_copy_string("", 0);
            out_len = 0;
        }
        RETVAL = out;
    OUTPUT:
        RETVAL
        out_len
    CLEANUP:
        Safefree(out);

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
        if (!JS_IsUndefined(pqjs->current_this)) {
            stack_push(aTHX_ pqjs, JS_DupValue(pqjs->ctx, pqjs->current_this));
        } else {
            stack_push(aTHX_ pqjs, JS_UNDEFINED);
        }

void
enum(self, idx, flags)
    SV *self
    int idx
    int flags
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue obj = stack_get(aTHX_ pqjs, idx);
        JSPropertyEnum *props;
        uint32_t prop_count;
        int gpn_flags = JS_GPN_STRING_MASK;

        if (JS_GetOwnPropertyNames(pqjs->ctx, &props, &prop_count, obj, gpn_flags) != 0) {
            stack_push(aTHX_ pqjs, JS_UNDEFINED);
        } else {
            JSValue arr = JS_NewArray(pqjs->ctx);
            for (uint32_t i = 0; i < prop_count; i++) {
                JSValue key = JS_AtomToString(pqjs->ctx, props[i].atom);
                JS_SetPropertyUint32(pqjs->ctx, arr, i, key);
                JS_FreeAtom(pqjs->ctx, props[i].atom);
            }
            js_free(pqjs->ctx, props);

            JS_DefinePropertyValueStr(pqjs->ctx, arr, "__qjs_enum_index",
                                      JS_NewInt32(pqjs->ctx, 0),
                                      JS_PROP_CONFIGURABLE | JS_PROP_WRITABLE);
            JS_DefinePropertyValueStr(pqjs->ctx, arr, "__qjs_enum_target",
                                      JS_DupValue(pqjs->ctx, obj),
                                      JS_PROP_CONFIGURABLE | JS_PROP_WRITABLE);
            stack_push(aTHX_ pqjs, arr);
        }

int
next(self, enum_idx, get_value)
    SV *self
    int enum_idx
    int get_value
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue enumer = stack_get(aTHX_ pqjs, enum_idx);
        if (JS_VALUE_GET_TAG(enumer) != JS_TAG_OBJECT) {
            RETVAL = 0;
        } else {
            JSValue idx_val = JS_GetPropertyStr(pqjs->ctx, enumer, "__qjs_enum_index");
            JSValue len_val = JS_GetPropertyStr(pqjs->ctx, enumer, "length");
            uint32_t idx = 0;
            uint32_t len = 0;
            JS_ToUint32(pqjs->ctx, &idx, idx_val);
            JS_ToUint32(pqjs->ctx, &len, len_val);
            JS_FreeValue(pqjs->ctx, idx_val);
            JS_FreeValue(pqjs->ctx, len_val);

            if (idx >= len) {
                RETVAL = 0;
            } else {
                JSValue key = JS_GetPropertyUint32(pqjs->ctx, enumer, idx);
                JS_DefinePropertyValueStr(pqjs->ctx, enumer, "__qjs_enum_index",
                                          JS_NewInt32(pqjs->ctx, idx + 1),
                                          JS_PROP_CONFIGURABLE | JS_PROP_WRITABLE);
                stack_push(aTHX_ pqjs, key);
                if (get_value) {
                    JSValue target = JS_GetPropertyStr(pqjs->ctx, enumer, "__qjs_enum_target");
                    JSValue val = JS_UNDEFINED;
                    if (!JS_IsException(target)) {
                        JSAtom atom = JS_ValueToAtom(pqjs->ctx, key);
                        if (atom != JS_ATOM_NULL) {
                            val = JS_GetProperty(pqjs->ctx, target, atom);
                            JS_FreeAtom(pqjs->ctx, atom);
                        }
                    }
                    JS_FreeValue(pqjs->ctx, target);
                    stack_push(aTHX_ pqjs, val);
                }
                RETVAL = 1;
            }
        }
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
        size_t psize;
        RETVAL = JS_GetArrayBuffer(pqjs->ctx, &psize, buf);

        JSValue global = JS_GetGlobalObject(pqjs->ctx);
        JSValue ctor = JS_GetPropertyStr(pqjs->ctx, global, "Uint8Array");
        JSValue arg = JS_DupValue(pqjs->ctx, buf);
        JSValue typed = JS_CallConstructor(pqjs->ctx, ctor, 1, &arg);
        JS_FreeValue(pqjs->ctx, arg);
        JS_FreeValue(pqjs->ctx, ctor);
        JS_FreeValue(pqjs->ctx, global);
        JS_FreeValue(pqjs->ctx, buf);

        if (JS_IsException(typed)) {
            JSValue exc = JS_GetException(pqjs->ctx);
            JS_FreeValue(pqjs->ctx, exc);
            typed = JS_NewArrayBuffer(pqjs->ctx, NULL, size, NULL, NULL, 0);
            RETVAL = JS_GetArrayBuffer(pqjs->ctx, &psize, typed);
        }

        stack_push(aTHX_ pqjs, typed);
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
        if (!RETVAL) {
            size_t offset = 0;
            size_t length = 0;
            size_t bpe = 0;
            JSValue buf = JS_GetTypedArrayBuffer(pqjs->ctx, val, &offset, &length, &bpe);
            if (JS_IsException(buf)) {
                JSValue exc = JS_GetException(pqjs->ctx);
                JS_FreeValue(pqjs->ctx, exc);
                out_size = 0;
                RETVAL = NULL;
            } else {
                size_t buf_size = 0;
                uint8_t *base = JS_GetArrayBuffer(pqjs->ctx, &buf_size, buf);
                if (base) {
                    RETVAL = base + offset;
                    out_size = length * bpe;
                } else {
                    RETVAL = NULL;
                    out_size = 0;
                }
                JS_FreeValue(pqjs->ctx, buf);
            }
        }
    OUTPUT:
        RETVAL
        out_size

void
push_pointer(self, ptr)
    SV *self
    void *ptr
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue obj = JS_NewObject(pqjs->ctx);
        JS_DefinePropertyValueStr(pqjs->ctx, obj, "__qjs_pointer_value",
                                  JS_NewInt64(pqjs->ctx, (int64_t)ptr),
                                  JS_PROP_CONFIGURABLE | JS_PROP_WRITABLE);
        stack_push(aTHX_ pqjs, obj);

void *
get_pointer(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        JSValue val = stack_get(aTHX_ pqjs, idx);
        void *ptr = qjs_get_pointer(aTHX_ pqjs, val);
        if (!ptr) {
            int64_t i = 0;
            JS_ToInt64(pqjs->ctx, &i, val);
            ptr = (void *)i;
        }
        RETVAL = ptr;
    OUTPUT:
        RETVAL

void *
require_pointer(self, idx)
    SV *self
    int idx
    CODE:
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        int norm = normalize_index(aTHX_ pqjs, idx);
        if (norm < 0 || norm >= pqjs->stack_size) {
            char msg[128];
            snprintf(msg, sizeof(msg), "pointer required, found none (stack index %d)", idx);
            qjs_throw_type_error(aTHX_ pqjs, msg);
        }
        JSValue val = pqjs->stack[norm];
        if (!qjs_is_pointer_obj(aTHX_ pqjs, val)) {
            const char *type = qjs_type_name(aTHX_ pqjs, val, 0);
            char msg[128];
            snprintf(msg, sizeof(msg), "pointer required, found %s (stack index %d)", type, idx);
            qjs_throw_type_error(aTHX_ pqjs, msg);
        }
        RETVAL = qjs_get_pointer(aTHX_ pqjs, val);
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
        perl_qjs_s *pqjs = get_qjs(aTHX_ self);
        char key[32];
        snprintf(key, sizeof(key), "%p", (void*)callback);
        /* hv_store takes ownership, so we increment refcount */
        (void)hv_store(pqjs->callbacks, key, strlen(key), SvREFCNT_inc(callback), 0);

        perl_callback_data *cb_data;
        Newxz(cb_data, 1, perl_callback_data);
        cb_data->cb = callback;
        cb_data->func = JS_UNDEFINED;
        cb_data->return_count = 1;
        cb_data->nargs = nargs;
        cb_data->next = pqjs->callback_data;
        pqjs->callback_data = cb_data;

        int id = register_callback_data(aTHX_ pqjs, cb_data);
        int length = (nargs < 0) ? 0 : nargs;
        JSValue func = JS_NewCFunctionMagic(
            pqjs->ctx,
            perl_callback_handler_magic,
            "",
            length,
            JS_CFUNC_constructor_or_func_magic,
            id
        );
        cb_data->func = JS_DupValue(pqjs->ctx, func);

        stack_push(aTHX_ pqjs, func);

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
            pqjs->exception_thrown = 1;
            croak(QJS_THROW_MARKER);
        }
