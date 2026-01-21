#define PERL_NO_GET_CONTEXT
#include "EXTERN.h"
#include "perl.h"
#include "XSUB.h"

#include "lib/QuickJS/C/quickjs_perl.c"

MODULE = QuickJS    PACKAGE = QuickJS::Vm

PROTOTYPES: DISABLE

SV *
perl_duk_new(classname, max_memory, timeout)
    const char *classname
    size_t max_memory
    int timeout

void
push_undefined(self)
    SV *self
    CODE:
        perl_push_undefined(get_qjs(self));

void
push_null(self)
    SV *self
    CODE:
        perl_push_null(get_qjs(self));

void
push_true(self)
    SV *self
    CODE:
        perl_push_true(get_qjs(self));

void
push_false(self)
    SV *self
    CODE:
        perl_push_false(get_qjs(self));

void
push_number(self, num)
    SV *self
    double num
    CODE:
        perl_push_number(get_qjs(self), num);

void
push_int(self, num)
    SV *self
    int num
    CODE:
        perl_push_int(get_qjs(self), num);

void
push_string(self, str)
    SV *self
    const char *str
    CODE:
        perl_push_string(get_qjs(self), str);

void
push_lstring(self, str, len)
    SV *self
    const char *str
    size_t len
    CODE:
        perl_push_lstring(get_qjs(self), str, len);

int
push_object(self)
    SV *self
    CODE:
        RETVAL = perl_push_object(get_qjs(self));
    OUTPUT:
        RETVAL

int
push_array(self)
    SV *self
    CODE:
        RETVAL = perl_push_array(get_qjs(self));
    OUTPUT:
        RETVAL

void
pop(self)
    SV *self
    CODE:
        perl_pop(get_qjs(self));

void
pop_n(self, n)
    SV *self
    int n
    CODE:
        perl_pop_n(get_qjs(self), n);

void
pop_2(self)
    SV *self
    CODE:
        perl_pop_2(get_qjs(self));

int
get_top(self)
    SV *self
    CODE:
        RETVAL = perl_get_top(get_qjs(self));
    OUTPUT:
        RETVAL

int
get_type(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_get_type(get_qjs(self), idx);
    OUTPUT:
        RETVAL

const char *
get_string(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_get_string(get_qjs(self), idx);
    OUTPUT:
        RETVAL

double
get_number(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_get_number(get_qjs(self), idx);
    OUTPUT:
        RETVAL

int
get_int(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_get_int(get_qjs(self), idx);
    OUTPUT:
        RETVAL

int
get_boolean(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_get_boolean(get_qjs(self), idx);
    OUTPUT:
        RETVAL

int
is_function(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_is_function(get_qjs(self), idx);
    OUTPUT:
        RETVAL

int
is_array(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_is_array(get_qjs(self), idx);
    OUTPUT:
        RETVAL

int
is_object(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_is_object(get_qjs(self), idx);
    OUTPUT:
        RETVAL

int
is_string(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_is_string(get_qjs(self), idx);
    OUTPUT:
        RETVAL

int
is_number(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_is_number(get_qjs(self), idx);
    OUTPUT:
        RETVAL

void
dup(self, idx)
    SV *self
    int idx
    CODE:
        perl_dup(get_qjs(self), idx);

int
get_prop_string(self, idx, key)
    SV *self
    int idx
    const char *key
    CODE:
        RETVAL = perl_get_prop_string(get_qjs(self), idx, key);
    OUTPUT:
        RETVAL

int
put_prop_string(self, idx, key)
    SV *self
    int idx
    const char *key
    CODE:
        RETVAL = perl_put_prop_string(get_qjs(self), idx, key);
    OUTPUT:
        RETVAL

int
put_prop(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_put_prop(get_qjs(self), idx);
    OUTPUT:
        RETVAL

int
put_prop_index(self, obj_idx, arr_idx)
    SV *self
    int obj_idx
    int arr_idx
    CODE:
        RETVAL = perl_put_prop_index(get_qjs(self), obj_idx, arr_idx);
    OUTPUT:
        RETVAL

int
get_prop_index(self, obj_idx, arr_idx)
    SV *self
    int obj_idx
    int arr_idx
    CODE:
        RETVAL = perl_get_prop_index(get_qjs(self), obj_idx, arr_idx);
    OUTPUT:
        RETVAL

int
del_prop(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_del_prop(get_qjs(self), idx);
    OUTPUT:
        RETVAL

int
eval_string(self, code)
    SV *self
    const char *code
    CODE:
        RETVAL = perl_eval_string(get_qjs(self), code);
    OUTPUT:
        RETVAL

int
peval_string(self, code)
    SV *self
    const char *code
    CODE:
        RETVAL = perl_peval_string(get_qjs(self), code);
    OUTPUT:
        RETVAL

int
eval(self)
    SV *self
    CODE:
        RETVAL = perl_eval(get_qjs(self));
    OUTPUT:
        RETVAL

int
peval(self)
    SV *self
    CODE:
        RETVAL = perl_peval(get_qjs(self));
    OUTPUT:
        RETVAL

int
call(self, nargs)
    SV *self
    int nargs
    CODE:
        RETVAL = perl_call(get_qjs(self), nargs);
    OUTPUT:
        RETVAL

int
pcall(self, nargs)
    SV *self
    int nargs
    CODE:
        RETVAL = perl_pcall(get_qjs(self), nargs);
    OUTPUT:
        RETVAL

int
call_method(self, nargs)
    SV *self
    int nargs
    CODE:
        RETVAL = perl_call_method(get_qjs(self), nargs);
    OUTPUT:
        RETVAL

int
pcall_method(self, nargs)
    SV *self
    int nargs
    CODE:
        RETVAL = perl_pcall_method(get_qjs(self), nargs);
    OUTPUT:
        RETVAL

int
pnew(self, nargs)
    SV *self
    int nargs
    CODE:
        RETVAL = perl_pnew(get_qjs(self), nargs);
    OUTPUT:
        RETVAL

void
push_global_object(self)
    SV *self
    CODE:
        perl_push_global_object(get_qjs(self));

void
push_global_stash(self)
    SV *self
    CODE:
        perl_push_global_stash(get_qjs(self));

int
get_global_string(self, key)
    SV *self
    const char *key
    CODE:
        RETVAL = perl_get_global_string(get_qjs(self), key);
    OUTPUT:
        RETVAL

int
put_global_string(self, key)
    SV *self
    const char *key
    CODE:
        RETVAL = perl_put_global_string(get_qjs(self), key);
    OUTPUT:
        RETVAL

const char *
safe_to_string(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_safe_to_string(get_qjs(self), idx);
    OUTPUT:
        RETVAL

void *
get_heapptr(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_get_heapptr(get_qjs(self), idx);
    OUTPUT:
        RETVAL

void
push_heapptr(self, ptr)
    SV *self
    void *ptr
    CODE:
        perl_push_heapptr(get_qjs(self), ptr);

void *
require_heapptr(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_require_heapptr(get_qjs(self), idx);
    OUTPUT:
        RETVAL

void
push_this(self)
    SV *self
    CODE:
        perl_push_this(get_qjs(self));

void
enum(self, idx, flags)
    SV *self
    int idx
    int flags
    CODE:
        perl_enum(get_qjs(self), idx, flags);

int
next(self, enum_idx, get_value)
    SV *self
    int enum_idx
    int get_value
    CODE:
        RETVAL = perl_next(get_qjs(self), enum_idx, get_value);
    OUTPUT:
        RETVAL

void
set_finalizer(self, idx)
    SV *self
    int idx
    CODE:
        perl_set_finalizer(get_qjs(self), idx);

void *
push_fixed_buffer(self, size)
    SV *self
    size_t size
    CODE:
        RETVAL = perl_push_fixed_buffer(get_qjs(self), size);
    OUTPUT:
        RETVAL

void *
get_buffer_data(self, idx, out_size)
    SV *self
    int idx
    size_t &out_size
    CODE:
        RETVAL = perl_get_buffer_data(get_qjs(self), idx, &out_size);
    OUTPUT:
        RETVAL
        out_size

void
push_pointer(self, ptr)
    SV *self
    void *ptr
    CODE:
        perl_push_pointer(get_qjs(self), ptr);

void *
get_pointer(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_get_pointer(get_qjs(self), idx);
    OUTPUT:
        RETVAL

int
has_prop_string(self, idx, key)
    SV *self
    int idx
    const char *key
    CODE:
        RETVAL = perl_has_prop_string(get_qjs(self), idx, key);
    OUTPUT:
        RETVAL

void
perl_duk_set_timeout(self, timeout)
    SV *self
    int timeout
    CODE:
        perl_duk_set_timeout(get_qjs(self), timeout);

void
perl_duk_resize_memory(self, max_memory)
    SV *self
    size_t max_memory
    CODE:
        perl_duk_resize_memory(get_qjs(self), max_memory);

void
perl_duk_reset_top(self)
    SV *self
    CODE:
        perl_duk_reset_top(get_qjs(self));

int
perl_duk_safe_call(self, func, nargs, nrets)
    SV *self
    SV *func
    int nargs
    int nrets
    CODE:
        RETVAL = perl_duk_safe_call(get_qjs(self), func, nargs, nrets);
    OUTPUT:
        RETVAL

void
perl_push_function(self, callback, nargs)
    SV *self
    SV *callback
    int nargs
    CODE:
        perl_push_c_function(get_qjs(self), callback, nargs);

void
free_perl_duk(self)
    SV *self
    CODE:
        perl_free_perl_duk(get_qjs(self));

void
destroy_heap(self)
    SV *self
    CODE:
        perl_destroy_heap(get_qjs(self));

int
duk_sv_is_number(sv)
    SV *sv

SV *
perl_duk_get_utf8_string(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_duk_get_utf8_string(get_qjs(self), idx);
    OUTPUT:
        RETVAL

SV *
perl_duk_require_context(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_duk_require_context(get_qjs(self), idx);
    OUTPUT:
        RETVAL

void
poke_buffer(to, from, sz)
    IV to
    IV from
    IV sz
    CODE:
        poke_buffer(to, from, sz);

const char *
base64_encode(self, idx)
    SV *self
    int idx
    CODE:
        RETVAL = perl_base64_encode(get_qjs(self), idx);
    OUTPUT:
        RETVAL

void
base64_decode(self, idx)
    SV *self
    int idx
    CODE:
        perl_base64_decode(get_qjs(self), idx);
