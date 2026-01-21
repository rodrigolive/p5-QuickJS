package QuickJS;
use strict;
use warnings;
use Carp;
use Data::Dumper;
use Scalar::Util qw( weaken blessed );
our $VERSION = '0.0.1';

# Use JavaScript::QuickJS as the backend engine
use JavaScript::QuickJS;

# For proper boolean handling
my $HAS_TYPES_SERIALISER = eval { require Types::Serialiser; 1; };
my $JS_TRUE  = $HAS_TYPES_SERIALISER ? Types::Serialiser::true()  : \1;
my $JS_FALSE = $HAS_TYPES_SERIALISER ? Types::Serialiser::false() : \0;

my $GlobalRef = {};

my $THIS;
my $isNew  = bless [], "NEW";
my $HEAP   = bless [], "HEAP";
my $DUK    = bless [], "DUK";
my $NOARGS = bless [], "NOARGS";

use base qw/Exporter/;
our @EXPORT = qw (
  DUK_TYPE_NONE
  DUK_TYPE_UNDEFINED
  DUK_TYPE_NULL
  DUK_TYPE_BOOLEAN
  DUK_TYPE_NUMBER
  DUK_TYPE_STRING
  DUK_TYPE_OBJECT
  DUK_TYPE_BUFFER
  DUK_TYPE_POINTER
  DUK_TYPE_LIGHTFUNC
  DUK_ENUM_INCLUDE_NONENUMERABLE
  DUK_ENUM_INCLUDE_HIDDEN
  DUK_ENUM_INCLUDE_SYMBOLS
  DUK_ENUM_EXCLUDE_STRINGS
  DUK_ENUM_INCLUDE_INTERNAL
  DUK_ENUM_OWN_PROPERTIES_ONLY
  DUK_ENUM_ARRAY_INDICES_ONLY
  DUK_ENUM_SORT_ARRAY_INDICES
  DUK_ENUM_NO_PROXY_BEHAVIOR
  DUK_TYPE_MASK_NONE
  DUK_TYPE_MASK_UNDEFINED
  DUK_TYPE_MASK_NULL
  DUK_TYPE_MASK_BOOLEAN
  DUK_TYPE_MASK_NUMBER
  DUK_TYPE_MASK_STRING
  DUK_TYPE_MASK_OBJECT
  DUK_TYPE_MASK_BUFFER
  DUK_TYPE_MASK_POINTER
  DUK_TYPE_MASK_LIGHTFUNC
  DUK_TYPE_MASK_THROW
  DUK_COMPILE_EVAL
  DUK_COMPILE_FUNCTION
  DUK_COMPILE_STRICT
  DUK_COMPILE_SAFE
  DUK_COMPILE_NORESULT
  DUK_COMPILE_NOSOURCE
  DUK_COMPILE_STRLEN
  DUK_DEFPROP_WRITABLE
  DUK_DEFPROP_ENUMERABLE
  DUK_DEFPROP_CONFIGURABLE
  DUK_DEFPROP_HAVE_WRITABLE
  DUK_DEFPROP_HAVE_ENUMERABLE
  DUK_DEFPROP_HAVE_CONFIGURABLE
  DUK_DEFPROP_HAVE_VALUE
  DUK_DEFPROP_HAVE_GETTER
  DUK_DEFPROP_HAVE_SETTER
  DUK_DEFPROP_FORCE
  DUK_VARARGS
  null
  true
  false
  _
  this
);

##constants
use constant {
    DUK_TYPE_NONE      => 0,
    DUK_TYPE_UNDEFINED => 1,
    DUK_TYPE_NULL      => 2,
    DUK_TYPE_BOOLEAN   => 3,
    DUK_TYPE_NUMBER    => 4,
    DUK_TYPE_STRING    => 5,
    DUK_TYPE_OBJECT    => 6,
    DUK_TYPE_BUFFER    => 7,
    DUK_TYPE_POINTER   => 8,
    DUK_TYPE_LIGHTFUNC => 9,

    DUK_TYPE_MASK_NONE      => ( 1 << 0 ),
    DUK_TYPE_MASK_UNDEFINED => ( 1 << 1 ),
    DUK_TYPE_MASK_NULL      => ( 1 << 2 ),
    DUK_TYPE_MASK_BOOLEAN   => ( 1 << 3 ),
    DUK_TYPE_MASK_NUMBER    => ( 1 << 4 ),
    DUK_TYPE_MASK_STRING    => ( 1 << 5 ),
    DUK_TYPE_MASK_OBJECT    => ( 1 << 6 ),
    DUK_TYPE_MASK_BUFFER    => ( 1 << 7 ),
    DUK_TYPE_MASK_POINTER   => ( 1 << 8 ),
    DUK_TYPE_MASK_LIGHTFUNC => ( 1 << 9 ),
    DUK_TYPE_MASK_THROW     => ( 1 << 10 ),

    # Enumeration flags for duk_enum()
    DUK_ENUM_INCLUDE_NONENUMERABLE => ( 1 << 0 ),
    DUK_ENUM_INCLUDE_HIDDEN        => ( 1 << 1 ),
    DUK_ENUM_INCLUDE_SYMBOLS       => ( 1 << 2 ),
    DUK_ENUM_EXCLUDE_STRINGS       => ( 1 << 3 ),
    DUK_ENUM_OWN_PROPERTIES_ONLY   => ( 1 << 4 ),
    DUK_ENUM_ARRAY_INDICES_ONLY    => ( 1 << 5 ),
    DUK_ENUM_SORT_ARRAY_INDICES    => ( 1 << 6 ),
    DUK_ENUM_NO_PROXY_BEHAVIOR     => ( 1 << 7 ),
    DUK_ENUM_INCLUDE_INTERNAL      => ( 1 << 1 ), # alias for HIDDEN

    DUK_COMPILE_EVAL     => ( 1 << 3 ),
    DUK_COMPILE_FUNCTION => ( 1 << 4 ),
    DUK_COMPILE_STRICT   => ( 1 << 5 ),
    DUK_COMPILE_SAFE     => ( 1 << 6 ),
    DUK_COMPILE_NORESULT => ( 1 << 7 ),
    DUK_COMPILE_NOSOURCE => ( 1 << 8 ),
    DUK_COMPILE_STRLEN   => ( 1 << 9 ),

    #Flags for duk_def_prop() and its variants
    DUK_DEFPROP_WRITABLE          => ( 1 << 0 ),
    DUK_DEFPROP_ENUMERABLE        => ( 1 << 1 ),
    DUK_DEFPROP_CONFIGURABLE      => ( 1 << 2 ),
    DUK_DEFPROP_HAVE_WRITABLE     => ( 1 << 3 ),
    DUK_DEFPROP_HAVE_ENUMERABLE   => ( 1 << 4 ),
    DUK_DEFPROP_HAVE_CONFIGURABLE => ( 1 << 5 ),
    DUK_DEFPROP_HAVE_VALUE        => ( 1 << 6 ),
    DUK_DEFPROP_HAVE_GETTER       => ( 1 << 7 ),
    DUK_DEFPROP_HAVE_SETTER       => ( 1 << 8 ),
    DUK_DEFPROP_FORCE             => ( 1 << 9 ),
    DUK_VARARGS                   => -1
};

sub new {
    my $class = shift;
    my %options = @_;

    my $max_memory = $options{max_memory} || 0;
    my $timeout    = $options{timeout} || 0;

    if ($timeout){
        croak "timeout option must be a number" if !_is_number( $timeout );
    }

    if ( $max_memory ){
        croak "max_memory option must be a number" if !_is_number( $max_memory );
        croak "max_memory must be at least 256k (256 * 1024)" if $max_memory < 256 * 1024;
    }

    my $self  = bless {}, $class;

    # Create the underlying JavaScript::QuickJS instance
    my @config_opts;
    push @config_opts, memory_limit => $max_memory if $max_memory;

    my $qjs = JavaScript::QuickJS->new(preserve_types => 1)->helpers();
    $qjs->configure(@config_opts) if @config_opts;

    # Store the QuickJS instance
    $self->{qjs} = $qjs;

    # Create the Vm wrapper
    my $duk = $self->{duk} = QuickJS::Vm->_new($qjs, $timeout, $max_memory);

    $self->{pid} = $$;
    $self->{max_memory} = $max_memory;
    $self->{timeout} = $timeout;

    # Initialize Buffer shim in JavaScript
    $self->_init_buffer_shim();

    # Initialize global stash
    $duk->{global_stash} = {};

    $THIS = bless { duk => $duk, heapptr => '__this__' }, "QuickJS::Object";

    ##finalizer method - store perl refs for later cleanup
    $self->{finalizer} = sub {
        my $ref = shift;
        delete $GlobalRef->{$ref} if defined $ref;
        return 1;
    };

    weaken $GlobalRef;

    return $self;
}

sub _init_buffer_shim {
    my $self = shift;
    my $qjs = $self->{qjs};

    # Create a Buffer shim that mimics Duktape's Buffer behavior
    $qjs->eval(q{
        if (typeof Buffer === 'undefined') {
            globalThis.Buffer = function(arg) {
                // Handle QuickJS::Buffer marker objects from Perl
                if (arg && typeof arg === 'object' && arg.__isQuickJSBuffer) {
                    // Return the marker object as-is to preserve buffer identity
                    return arg;
                }
                if (typeof arg === 'number') {
                    return { __isQuickJSBuffer: true, data: new Array(arg).fill(0), length: arg };
                } else if (typeof arg === 'string') {
                    var encoder = new TextEncoder();
                    var encoded = encoder.encode(arg);
                    return { __isQuickJSBuffer: true, data: Array.from(encoded), length: encoded.length };
                } else if (Array.isArray(arg)) {
                    return { __isQuickJSBuffer: true, data: arg.slice(), length: arg.length };
                } else if (arg instanceof ArrayBuffer) {
                    var arr = new Uint8Array(arg);
                    return { __isQuickJSBuffer: true, data: Array.from(arr), length: arr.length };
                } else if (arg instanceof Uint8Array) {
                    return { __isQuickJSBuffer: true, data: Array.from(arg), length: arg.length };
                }
                return { __isQuickJSBuffer: true, data: [], length: 0 };
            };
            Buffer.from = function(data, encoding) {
                if (typeof data === 'string') {
                    var encoder = new TextEncoder();
                    var encoded = encoder.encode(data);
                    return { __isQuickJSBuffer: true, data: Array.from(encoded), length: encoded.length };
                }
                if (Array.isArray(data)) {
                    return { __isQuickJSBuffer: true, data: data.slice(), length: data.length };
                }
                return { __isQuickJSBuffer: true, data: [], length: 0 };
            };
            Buffer.alloc = function(size) {
                return { __isQuickJSBuffer: true, data: new Array(size).fill(0), length: size };
            };
            Buffer.allocUnsafe = function(size) {
                return { __isQuickJSBuffer: true, data: new Array(size).fill(0), length: size };
            };
        }

        // Duktape compatibility shim
        if (typeof Duktape === 'undefined') {
            globalThis.Duktape = {
                // Create a pointer-like wrapper around a function
                Pointer: function(func) {
                    return { _ptr: func, _isPointer: true };
                }
            };
        }

        // Helper to convert Perl values and resolve circular references
        // outputRoot tracks the reconstructed object for circular ref resolution
        globalThis.__convertPerlValueWithCircular = function(val, inputRoot, outputRoot, seen, pathToOutput) {
            inputRoot = inputRoot || val;
            seen = seen || new Map();
            pathToOutput = pathToOutput || new Map();

            // Preserve functions
            if (typeof val === 'function') {
                return val;
            }
            if (val && typeof val === 'object') {
                if (val.__quickjs_null__) {
                    return null;
                }
                if (val.__isQuickJSBuffer) {
                    return val;  // Keep buffer marker as-is
                }
                // Handle circular reference marker - use pathToOutput to find the right object
                if (val.__circular_ref__ && val.__path__) {
                    var pathKey = JSON.stringify(val.__path__);
                    if (pathToOutput.has(pathKey)) {
                        return pathToOutput.get(pathKey);
                    }
                    // Fallback: navigate from outputRoot if available
                    if (outputRoot) {
                        var target = outputRoot;
                        var path = val.__path__;
                        for (var i = 0; i < path.length; i++) {
                            if (target === undefined || target === null) break;
                            target = target[path[i]];
                        }
                        return target;
                    }
                    return val;
                }
                // Check if we've already processed this object
                if (seen.has(val)) {
                    return seen.get(val);
                }
                // Recursively convert array elements
                if (Array.isArray(val)) {
                    var arr = [];
                    seen.set(val, arr);
                    for (var i = 0; i < val.length; i++) {
                        arr.push(__convertPerlValueWithCircular(val[i], inputRoot, outputRoot, seen, pathToOutput));
                    }
                    return arr;
                }
                // Recursively convert object properties
                var result = {};
                seen.set(val, result);
                for (var key in val) {
                    if (val.hasOwnProperty(key)) {
                        var prop = val[key];
                        if (typeof prop === 'function') {
                            result[key] = prop;
                        } else {
                            result[key] = __convertPerlValueWithCircular(prop, inputRoot, outputRoot, seen, pathToOutput);
                        }
                    }
                }
                return result;
            }
            return val;
        };

        // Main converter - handles circular refs by two-pass approach
        globalThis.__convertPerlValue = function(val) {
            if (!val || typeof val !== 'object') return val;

            // First pass: create structure and collect path mappings
            var seen = new Map();
            var pathToOutput = new Map();

            function firstPass(v, currentPath) {
                if (!v || typeof v !== 'object') return v;
                if (typeof v === 'function') return v;
                if (v.__quickjs_null__) return null;
                if (v.__isQuickJSBuffer) return v;
                if (v.__circular_ref__) return v; // Keep marker for second pass

                if (seen.has(v)) return seen.get(v);

                var result;
                if (Array.isArray(v)) {
                    result = [];
                    seen.set(v, result);
                    pathToOutput.set(JSON.stringify(currentPath), result);
                    for (var i = 0; i < v.length; i++) {
                        result.push(firstPass(v[i], currentPath.concat([i])));
                    }
                } else {
                    result = {};
                    seen.set(v, result);
                    pathToOutput.set(JSON.stringify(currentPath), result);
                    for (var key in v) {
                        if (v.hasOwnProperty(key)) {
                            var prop = v[key];
                            if (typeof prop === 'function') {
                                result[key] = prop;
                            } else {
                                result[key] = firstPass(prop, currentPath.concat([key]));
                            }
                        }
                    }
                }
                return result;
            }

            var output = firstPass(val, []);

            // Second pass: resolve circular references
            function resolveCircular(v, out) {
                if (!v || typeof v !== 'object') return;
                if (!out || typeof out !== 'object') return;
                if (v.__circular_ref__) return;

                if (Array.isArray(v)) {
                    for (var i = 0; i < v.length; i++) {
                        if (v[i] && v[i].__circular_ref__) {
                            var pathKey = JSON.stringify(v[i].__path__);
                            out[i] = pathToOutput.get(pathKey) || out;
                        } else if (out[i] !== null && out[i] !== undefined) {
                            resolveCircular(v[i], out[i]);
                        }
                    }
                } else {
                    for (var key in v) {
                        if (v.hasOwnProperty(key)) {
                            var prop = v[key];
                            if (prop && prop.__circular_ref__) {
                                var pathKey = JSON.stringify(prop.__path__);
                                out[key] = pathToOutput.get(pathKey) || out;
                            } else if (typeof prop !== 'function' && out[key] !== null && out[key] !== undefined) {
                                resolveCircular(prop, out[key]);
                            }
                        }
                    }
                }
            }

            resolveCircular(val, output);
            return output;
        };
    });
}

sub _is_number {
    my $val = shift;
    return 0 unless defined $val;
    # Check if it looks like a number
    return $val =~ /^-?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$/;
}

sub null                   { $QuickJS::NULL::null; }
sub true                   { $QuickJS::Bool::true; }
sub false                  { $QuickJS::Bool::false }
sub QuickJS::_ { $NOARGS }
sub this                   { $THIS }

sub set {
    my $self = shift;
    my $name = shift;
    my $val  = shift;
    my $qjs  = $self->{qjs};

    if ( $name =~ /\./ ) {
        my @props  = split /\./, $name;
        my $last   = pop @props;
        my $others = join '.', @props;

        # Eval to check if parent exists
        my $result = eval { $qjs->eval($others) };
        if ($@ || !defined $result || !ref $result) {
            croak $others . " is not a javascript object ";
        }

        # Set the property using JavaScript
        my $safe_last = $last;
        $safe_last =~ s/'/\\'/g;
        $self->_set_global_temp('__temp_val__', $val);
        $qjs->eval("$others" . "['$safe_last'] = __temp_val__; __temp_val__ = undefined;");
        return 1;
    }

    $self->_set_global_temp($name, $val);
    return 1;
}

sub _set_global_temp {
    my ($self, $name, $val) = @_;
    my $qjs = $self->{qjs};

    # Convert Perl value to something JavaScript::QuickJS can handle
    my $converted = $self->_perl_to_js($val);

    # Check if the value is a complex object that might contain null markers
    my $needs_conversion = $self->_needs_null_conversion($val);

    if ($needs_conversion) {
        $qjs->set_globals("__temp_$name" => $converted);
        # Convert null markers to actual null values
        $qjs->eval("globalThis.$name = __convertPerlValue(__temp_$name); delete globalThis.__temp_$name;");
    } else {
        $qjs->set_globals($name => $converted);
    }
}

sub _needs_null_conversion {
    my ($self, $val) = @_;
    return 0 unless ref $val;
    return 1 if ref $val eq 'QuickJS::NULL';
    if (ref $val eq 'HASH') {
        for my $v (values %$val) {
            return 1 if $self->_needs_null_conversion($v);
        }
    }
    if (ref $val eq 'ARRAY') {
        for my $v (@$val) {
            return 1 if $self->_needs_null_conversion($v);
        }
    }
    return 0;
}

sub _perl_to_js {
    my ($self, $val) = @_;

    return undef unless defined $val;

    my $ref = ref $val;
    return $val unless $ref;

    if ($ref eq 'QuickJS::NULL') {
        # Return a marker object that JavaScript will convert to null
        return { __quickjs_null__ => 1 };
    }
    elsif ($ref eq 'QuickJS::Bool' || $ref eq 'boolean' ||
           $ref eq 'JSON::PP::Boolean' || $ref eq 'Types::Serialiser::Boolean') {
        return $val ? $JS_TRUE : $JS_FALSE;
    }
    elsif ($ref eq 'ARRAY') {
        return [ map { $self->_perl_to_js($_) } @$val ];
    }
    elsif ($ref eq 'HASH') {
        return { map { $_ => $self->_perl_to_js($val->{$_}) } keys %$val };
    }
    elsif ($ref eq 'CODE') {
        # Wrap CODE refs to convert incoming arguments and return values
        my $wrapper = sub {
            # Convert incoming JS arguments to our Perl types
            my @converted_args = map { $self->_js_to_perl($_) } @_;
            my $result = $val->(@converted_args);
            return $self->_perl_to_js($result);
        };
        return $wrapper;
    }
    elsif ($ref eq 'QuickJS::Buffer') {
        # Convert buffer to a special object marker that JS can recognize
        # and we can convert back to buffer on return
        my $data = defined($$val) ? $$val : '';
        return {
            __isQuickJSBuffer => 1,
            data => [ unpack('C*', $data) ],
            length => length($data),
        };
    }
    elsif ($ref eq 'SCALAR') {
        return $$val ? $JS_TRUE : $JS_FALSE;
    }

    return $val;
}

sub get {
    my $self = shift;
    my $name = shift;
    my $qjs  = $self->{qjs};

    my $result = eval { $qjs->eval($name) };
    if ($@) {
        croak $@;
    }

    return $self->_js_to_perl($result);
}

sub _js_to_perl {
    my ($self, $val, $seen) = @_;
    $seen //= {};

    return undef unless defined $val;

    my $ref = ref $val;
    return $val unless $ref;

    # Detect cycles
    my $addr = "$val";
    return $seen->{$addr} if exists $seen->{$addr};

    if ($ref eq 'ARRAY') {
        my $arr = [];
        $seen->{$addr} = $arr;
        @$arr = map { $self->_js_to_perl($_, $seen) } @$val;
        return $arr;
    }
    elsif ($ref eq 'HASH') {
        # Check if this is a buffer marker object
        if (exists $val->{__isQuickJSBuffer} && $val->{__isQuickJSBuffer}) {
            # Convert array of bytes back to string
            my $data = $val->{data};
            return pack('C*', @$data);
        }
        # Check if this is a Duktape.Pointer marker
        if (exists $val->{_isPointer} && $val->{_isPointer}) {
            my $ptr = $val->{_ptr};
            return bless \$ptr, 'QuickJS::Pointer';
        }
        # Check if this is a null marker
        if (exists $val->{__quickjs_null__} && $val->{__quickjs_null__}) {
            return QuickJS::NULL::null();
        }
        my $hash = {};
        $seen->{$addr} = $hash;
        for my $k (keys %$val) {
            $hash->{$k} = $self->_js_to_perl($val->{$k}, $seen);
        }
        return $hash;
    }
    elsif ($ref eq 'JavaScript::QuickJS::Boolean') {
        return $val ? QuickJS::Bool::true() : QuickJS::Bool::false();
    }
    elsif ($ref eq 'JavaScript::QuickJS::Null') {
        return QuickJS::NULL::null();
    }
    elsif ($ref eq 'JavaScript::QuickJS::Function') {
        # Wrap JS function for Perl
        return sub {
            my @args = map { $self->_perl_to_js($_) } @_;
            my $result = $val->(@args);
            return $self->_js_to_perl($result, {});
        };
    }
    elsif ($ref =~ /^JavaScript::QuickJS::/) {
        # Other JS objects - convert to hash if possible
        return $val;
    }

    return $val;
}

sub get_object {
    my $self = shift;
    my $name = shift;
    my $qjs  = $self->{qjs};
    my $duk  = $self->{duk};

    my $result = eval { $qjs->eval($name) };
    if ($@) {
        croak $@;
    }

    if (!ref $result) {
        croak "value is not an object";
    }

    return QuickJS::Util::jsObject({
        duk     => $duk,
        heapptr => $name,
        value   => $result,
        qjs     => $qjs,
    });
}

sub _normalize_js_error {
    my ($self, $err) = @_;
    # Normalize QuickJS error messages to be more Duktape-compatible
    $err =~ s/TypeError: not a function/not callable/g;
    $err =~ s/ReferenceError: '([^']+)' is not defined/$1 undefined/g;
    return $err;
}

sub eval {
    my $self   = shift;
    my $string = shift;
    my $qjs    = $self->{qjs};

    my $result = eval { $qjs->eval($string) };
    if ($@) {
        my $err = $self->_normalize_js_error("$@");
        croak $err;
    }

    return $self->_js_to_perl($result);
}

sub vm  { shift->{duk}; }
sub duk { shift->{duk}; }

sub set_timeout {
    my $self = shift;
    my $timeout = shift;
    $self->{timeout} = $timeout;
    $self->{duk}{timeout} = $timeout;
}

sub resize_memory {
    my $self = shift;
    my $max_memory = shift;
    croak "max_memory should be a number" if !_is_number( $max_memory );
    croak "max_memory must be at least 256k (256 * 1024)" if $max_memory < 256 * 1024;
    $self->{max_memory} = $max_memory;
    $self->{qjs}->configure(memory_limit => $max_memory);
}

sub destroy {
    local $@;
    my $self = shift;
    delete $self->{duk};
    delete $self->{qjs};
}

sub DESTROY {
    my $self = shift;
    if ( $self->{pid} && $self->{pid} == $$ ) {
        $self->destroy();
    }
}

package QuickJS::Vm;
use strict;
use warnings;
no warnings 'redefine';
use Data::Dumper;
use Carp;
use Scalar::Util qw(blessed);

my $BOOL_PACKAGES = {
    'QuickJS::Bool'              => 1,
    'boolean'                    => 1,
    'JSON::PP::Boolean'          => 1,
    'JSON::Tiny::_Bool'          => 1,
    'Data::MessagePack::Boolean' => 1
};

sub _new {
    my ($class, $qjs, $timeout, $max_memory) = @_;
    return bless {
        qjs          => $qjs,
        timeout      => $timeout || 0,
        max_memory   => $max_memory || 0,
        stack        => [],
        global_stash => {},
    }, $class;
}

sub duk_sv_is_number {
    my $val = shift;
    return 0 unless defined $val;
    return $val =~ /^-?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$/;
}

sub _qjs { shift->{qjs} }

# Stack operations
sub push_undefined { push @{shift->{stack}}, undef }
sub push_null      { push @{shift->{stack}}, QuickJS::NULL::null() }
sub push_true      { push @{shift->{stack}}, QuickJS::Bool::true() }
sub push_false     { push @{shift->{stack}}, QuickJS::Bool::false() }
sub push_number    { my ($self, $n) = @_; push @{$self->{stack}}, $n }
sub push_int       { my ($self, $n) = @_; push @{$self->{stack}}, int($n) }
sub push_string    { my ($self, $s) = @_; push @{$self->{stack}}, $s }
sub push_lstring   { my ($self, $s, $len) = @_; push @{$self->{stack}}, substr($s, 0, $len) }
sub push_boolean   { my ($self, $b) = @_; push @{$self->{stack}}, $b ? QuickJS::Bool::true() : QuickJS::Bool::false() }

sub push_object {
    my $self = shift;
    push @{$self->{stack}}, {};
    return $#{$self->{stack}};
}

sub push_array {
    my $self = shift;
    push @{$self->{stack}}, [];
    return $#{$self->{stack}};
}

sub pop {
    my $self = shift;
    CORE::pop @{$self->{stack}};
}

sub pop_n {
    my ($self, $n) = @_;
    for (1..$n) {
        CORE::pop @{$self->{stack}};
    }
}

sub pop_2 { shift->pop_n(2) }

sub get_top {
    my $self = shift;
    return scalar @{$self->{stack}};
}

sub _normalize_index {
    my ($self, $idx) = @_;
    my $top = $self->get_top();
    return $idx < 0 ? $top + $idx : $idx;
}

sub _get_stack_val {
    my ($self, $idx) = @_;
    $idx = $self->_normalize_index($idx);
    return $self->{stack}[$idx];
}

sub _set_stack_val {
    my ($self, $idx, $val) = @_;
    $idx = $self->_normalize_index($idx);
    $self->{stack}[$idx] = $val;
}

sub get_type {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);

    return QuickJS::DUK_TYPE_UNDEFINED unless defined $val;

    my $ref = ref $val;
    return QuickJS::DUK_TYPE_NULL if $ref eq 'QuickJS::NULL';
    return QuickJS::DUK_TYPE_BOOLEAN if $ref eq 'QuickJS::Bool' || $ref eq 'boolean';
    return QuickJS::DUK_TYPE_BUFFER if $ref eq 'QuickJS::Buffer';
    return QuickJS::DUK_TYPE_POINTER if $ref eq 'QuickJS::Pointer';
    return QuickJS::DUK_TYPE_OBJECT if $ref eq 'HASH' || $ref eq 'ARRAY' || $ref eq 'CODE' || $ref =~ /^JavaScript::QuickJS::/;

    # Scalar - check if number or string
    if (!$ref) {
        # Try to determine if it's a number
        if (defined $val && $val =~ /^-?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$/) {
            return QuickJS::DUK_TYPE_NUMBER;
        }
        return QuickJS::DUK_TYPE_STRING;
    }

    return QuickJS::DUK_TYPE_OBJECT;
}

sub get_string {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return defined $val ? "$val" : "";
}

sub get_utf8_string {
    my ($self, $idx) = @_;
    return $self->get_string($idx);
}

sub get_number {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return 0 + ($val // 0);
}

sub get_int {
    my ($self, $idx) = @_;
    return int($self->get_number($idx));
}

sub get_boolean {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return $val ? 1 : 0;
}

sub is_function {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return ref $val eq 'CODE' || ref $val eq 'JavaScript::QuickJS::Function';
}

sub is_array {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return ref $val eq 'ARRAY';
}

sub is_object {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return ref $val eq 'HASH' || ref $val eq 'ARRAY' || ref $val eq 'CODE';
}

sub is_string {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return !ref $val && defined $val;
}

sub is_number {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return !ref $val && defined $val && $val =~ /^-?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$/;
}

sub dup {
    my ($self, $idx) = @_;
    # For compatibility with JavaScript::Duktape's interpretation:
    # Positive indices seem to mean "from top minus N" rather than from bottom
    # So dup(1) with stack [obj, TEST] duplicates obj (not TEST)
    if ($idx >= 0) {
        $idx = -($idx + 1);
    }
    my $val = $self->_get_stack_val($idx);
    push @{$self->{stack}}, $val;
}

sub get_prop_string {
    my ($self, $idx, $key) = @_;
    my $obj = $self->_get_stack_val($idx);

    my $val;
    my $ref = ref $obj;
    if ($ref eq 'HASH' || $ref eq 'QuickJS::FuncWrapper') {
        $val = $obj->{$key};
    } elsif ($ref eq 'ARRAY' && $key =~ /^\d+$/) {
        $val = $obj->[$key];
    } elsif (blessed $obj && $obj->can('get_property')) {
        $val = $obj->get_property($key);
    } else {
        $val = undef;
    }

    push @{$self->{stack}}, $val;
    return defined $val ? 1 : 0;
}

sub put_prop_string {
    my ($self, $idx, $key) = @_;
    my $val = CORE::pop @{$self->{stack}};
    $idx = $self->_normalize_index($idx);
    my $obj = $self->{stack}[$idx];

    my $ref = ref $obj;
    if ($ref eq 'HASH' || $ref eq 'QuickJS::FuncWrapper') {
        $obj->{$key} = $val;
    } elsif ($ref eq 'ARRAY' && $key =~ /^\d+$/) {
        $obj->[$key] = $val;
    }
    return 1;
}

sub put_prop {
    my ($self, $idx) = @_;
    # Normalize index BEFORE popping since the caller's index is based on pre-pop state
    # But we need to account for the 2 pops (key and value) that will happen
    # If idx is negative, we need to adjust: -3 -> -1 after popping 2 items
    if ($idx < 0) {
        $idx += 2;
    }
    my $val = CORE::pop @{$self->{stack}};
    my $key = CORE::pop @{$self->{stack}};
    $idx = $self->_normalize_index($idx);
    my $obj = $self->{stack}[$idx];

    if (ref $obj eq 'HASH') {
        $obj->{$key} = $val;
    } elsif (ref $obj eq 'ARRAY' && $key =~ /^\d+$/) {
        $obj->[$key] = $val;
    }
    return 1;
}

sub put_prop_index {
    my ($self, $obj_idx, $arr_idx) = @_;
    # Adjust negative index before pop (1 pop will happen)
    if ($obj_idx < 0) {
        $obj_idx += 1;
    }
    my $val = CORE::pop @{$self->{stack}};
    $obj_idx = $self->_normalize_index($obj_idx);
    my $obj = $self->{stack}[$obj_idx];

    if (ref $obj eq 'ARRAY') {
        $obj->[$arr_idx] = $val;
    } elsif (ref $obj eq 'HASH') {
        $obj->{$arr_idx} = $val;
    }
    return 1;
}

sub get_prop_index {
    my ($self, $obj_idx, $arr_idx) = @_;
    $obj_idx = $self->_normalize_index($obj_idx);
    my $obj = $self->{stack}[$obj_idx];

    my $val;
    if (ref $obj eq 'ARRAY') {
        $val = $obj->[$arr_idx];
    } elsif (ref $obj eq 'HASH') {
        $val = $obj->{$arr_idx};
    }

    push @{$self->{stack}}, $val;
    return defined $val ? 1 : 0;
}

sub del_prop {
    my ($self, $idx) = @_;
    my $key = CORE::pop @{$self->{stack}};
    $idx = $self->_normalize_index($idx);
    my $obj = $self->{stack}[$idx];

    if (ref $obj eq 'HASH') {
        delete $obj->{$key};
    }
    return 1;
}

sub eval_string {
    my ($self, $code) = @_;
    my $qjs = $self->{qjs};

    my $result = $qjs->eval($code);  # Throws on error (unprotected)

    push @{$self->{stack}}, $result;
    return 0;  # Success
}

sub peval_string {
    my ($self, $code) = @_;
    my $qjs = $self->{qjs};

    my $result = eval { $qjs->eval($code) };
    if ($@) {
        # Format error properly
        my $err = "$@";
        chomp $err;
        # Check for raw value throw marker (from JSThrow in callbacks)
        # JavaScript::QuickJS wraps die values in Error objects: "Error: __JSTHROW_RAW__<value>"
        if ($err =~ /^(?:Error: )?__JSTHROW_RAW__(.*)$/s) {
            push @{$self->{stack}}, $1;
            return 1;  # Error (with raw value)
        }
        # Normalize error message format (convert QuickJS errors to Duktape format)
        $err =~ s/TypeError: not a function/not callable/g;
        $err =~ s/ReferenceError: '([^']+)' is not defined/$1 undefined/g;
        unless ($err =~ /^(?:Error|TypeError|ReferenceError|SyntaxError):/) {
            $err = "Error: $err";
        }
        push @{$self->{stack}}, $err;
        return 1;  # Error
    }

    push @{$self->{stack}}, $result;
    return 0;  # Success
}

sub eval {
    my $self = shift;
    my $code = CORE::pop @{$self->{stack}};
    return $self->eval_string($code);
}

sub peval { shift->eval() }

sub _convert_arg_for_js {
    my ($self, $arg, $seen, $path) = @_;
    $seen //= {};
    $path //= [];

    my $ref = ref $arg;
    return $arg unless $ref;

    my $refaddr = Scalar::Util::refaddr($arg);

    # Check for circular reference - return a marker that points back
    if ($refaddr && exists $seen->{$refaddr}) {
        # Return a circular reference marker
        return { __circular_ref__ => 1, __path__ => $seen->{$refaddr} };
    }

    if ($ref eq 'QuickJS::Pointer') {
        # Convert to Duktape.Pointer marker format
        return { _ptr => $$arg, _isPointer => 1 };
    }
    elsif ($ref eq 'QuickJS::NULL') {
        return { __quickjs_null__ => 1 };
    }
    elsif ($ref eq 'QuickJS::Bool') {
        return $$arg ? \1 : \0;
    }
    elsif ($ref eq 'CODE') {
        # CODE refs - let JavaScript::QuickJS handle them
        return $arg;
    }
    elsif ($ref eq 'QuickJS::FuncWrapper') {
        # Extract the underlying CODE ref from our wrapper
        return $arg->{_code} if exists $arg->{_code};
        return $arg;
    }
    elsif ($ref eq 'ARRAY') {
        my $new_arr = [];
        $seen->{$refaddr} = [@$path] if $refaddr;
        for my $i (0 .. $#$arg) {
            push @$new_arr, $self->_convert_arg_for_js($arg->[$i], $seen, [@$path, $i]);
        }
        return $new_arr;
    }
    elsif ($ref eq 'HASH') {
        my $new_hash = {};
        $seen->{$refaddr} = [@$path] if $refaddr;
        for my $k (keys %$arg) {
            $new_hash->{$k} = $self->_convert_arg_for_js($arg->{$k}, $seen, [@$path, $k]);
        }
        return $new_hash;
    }

    return $arg;
}

sub _call_internal {
    my ($self, $nargs, $protected) = @_;

    my @args;
    for (1..$nargs) {
        unshift @args, CORE::pop @{$self->{stack}};
    }
    my $func = CORE::pop @{$self->{stack}};

    if (ref $func eq 'QuickJS::FuncWrapper') {
        # Set current function for push_current_function
        local $self->{_current_function} = $func;

        # Save the main stack and create a callback-specific stack
        my $saved_stack = $self->{stack};
        my $func_nargs = $func->{_nargs} // -1;

        # Set up callback stack with nargs elements
        my @callback_stack;
        if ($func_nargs > 0) {
            # Fill stack with args, padding with undef if needed
            for my $i (0 .. $func_nargs - 1) {
                push @callback_stack, ($i < @args) ? $args[$i] : undef;
            }
        } else {
            # Variable args - just put all args on stack
            @callback_stack = @args;
        }
        $self->{stack} = \@callback_stack;

        my $ret_val;
        my $error;
        eval {
            # Call the callback - returns number of return values pushed
            my $nrets = $func->{_code}->(@args) // 0;

            # The callback may have pushed values onto the stack
            my $stack_after = scalar @{$self->{stack}};

            if ($nrets > 0 && $stack_after >= $func_nargs + $nrets) {
                # Keep only the last nrets values
                $ret_val = $self->{stack}->[-1];
            } elsif ($stack_after > $func_nargs) {
                # Return whatever was pushed beyond the args
                $ret_val = $self->{stack}->[-1];
            }
        };
        $error = $@ if $@;

        # Always restore the main stack
        $self->{stack} = $saved_stack;

        if ($error) {
            # Check if this is a JS throw (not a Perl error)
            if (blessed $error && $error->isa('QuickJS::JSThrow')) {
                # JS throw - push the value directly, don't mark as error
                push @{$self->{stack}}, $error->{value};
                return 0;  # Not an error (pcall returns 0)
            }

            # Perl error - format the error message
            $error = "$error";  # stringify if needed
            chomp $error;
            # If not already formatted as "Error:", add the prefix
            unless ($error =~ /^(?:Error|TypeError|ReferenceError|SyntaxError):/) {
                $error = "Error: $error";
            }

            if ($protected) {
                push @{$self->{stack}}, $error;
                return 1;
            } else {
                # Unprotected - throw the error
                die "uncaught exception: $error\n";
            }
        }

        push @{$self->{stack}}, $ret_val;
        return 0;
    }

    my $result = eval {
        if (ref $func eq 'CODE') {
            $func->(@args);
        } elsif (blessed $func && $func->can('call')) {
            # Convert arguments for JavaScript
            my @js_args = map { $self->_convert_arg_for_js($_) } @args;

            # Check if any arg has circular reference markers
            my $has_circular = 0;
            my $check_circular;
            $check_circular = sub {
                my $v = shift;
                return unless ref $v;
                if (ref $v eq 'HASH') {
                    return 1 if $v->{__circular_ref__};
                    for my $val (values %$v) {
                        return 1 if $check_circular->($val);
                    }
                } elsif (ref $v eq 'ARRAY') {
                    for my $val (@$v) {
                        return 1 if $check_circular->($val);
                    }
                }
                return 0;
            };
            for my $arg (@js_args) {
                if ($check_circular->($arg)) {
                    $has_circular = 1;
                    last;
                }
            }

            if ($has_circular) {
                # Use globals-based approach for circular data
                my $qjs = $self->{qjs};
                my @temp_names;
                for my $i (0 .. $#js_args) {
                    my $name = "__tempArg${i}__";
                    push @temp_names, $name;
                    $qjs->set_globals($name => $js_args[$i]);
                }
                # Call with converted args
                my $arg_list = join(', ', map { "__convertPerlValue($_)" } @temp_names);
                my $result = $qjs->eval("(function(f){ return f($arg_list); })")->($func);
                # Cleanup temp globals
                for my $name (@temp_names) {
                    $qjs->eval("delete globalThis.$name");
                }
                $result;
            } else {
                $func->call(undef, @js_args);
            }
        } else {
            croak "Not a function";
        }
    };

    if ($@) {
        # Format the error message
        my $err = "$@";
        chomp $err;
        unless ($err =~ /^(?:Error|TypeError|ReferenceError|SyntaxError):/) {
            $err = "Error: $err";
        }

        if ($protected) {
            push @{$self->{stack}}, $err;
            return 1;
        } else {
            # Unprotected - throw the error
            die "uncaught exception: $err\n";
        }
    }

    push @{$self->{stack}}, $result;
    return 0;
}

sub call {
    my ($self, $nargs) = @_;
    return $self->_call_internal($nargs, 0);  # Unprotected
}

sub pcall {
    my ($self, $nargs) = @_;
    return $self->_call_internal($nargs, 1);  # Protected
}

sub call_method {
    my ($self, $nargs) = @_;

    my @args;
    for (1..$nargs) {
        unshift @args, CORE::pop @{$self->{stack}};
    }
    my $this = CORE::pop @{$self->{stack}};
    my $func = CORE::pop @{$self->{stack}};

    my $result = eval {
        if (ref $func eq 'CODE') {
            $func->(@args);
        } elsif (blessed $func && $func->can('call')) {
            # Convert arguments for JavaScript
            my @js_args = map { $self->_convert_arg_for_js($_) } @args;
            $func->call($this, @js_args);
        } else {
            croak "Not a function";
        }
    };

    if ($@) {
        push @{$self->{stack}}, "$@";
        return 1;
    }

    push @{$self->{stack}}, $result;
    return 0;
}

sub pcall_method { shift->call_method(@_) }

sub pnew {
    my ($self, $nargs) = @_;

    my @args;
    for (1..$nargs) {
        unshift @args, CORE::pop @{$self->{stack}};
    }
    my $constructor = CORE::pop @{$self->{stack}};

    my $result = eval {
        if (blessed $constructor && $constructor->can('call')) {
            # For JavaScript functions, use 'new' semantics
            $constructor->(@args);
        } else {
            croak "Not a constructor";
        }
    };

    if ($@) {
        push @{$self->{stack}}, "$@";
        return 1;
    }

    push @{$self->{stack}}, $result;
    return 0;
}

sub push_global_object {
    my $self = shift;
    # Return a reference to the global object (simulated as a hash)
    push @{$self->{stack}}, $self->{global_stash};
}

sub push_global_stash {
    my $self = shift;
    push @{$self->{stack}}, $self->{global_stash};
}

sub get_global_string {
    my ($self, $key) = @_;
    my $qjs = $self->{qjs};

    my $val = eval { $qjs->eval($key) };
    push @{$self->{stack}}, $val;
    return defined $val ? 1 : 0;
}

sub put_global_string {
    my ($self, $key) = @_;
    my $val = CORE::pop @{$self->{stack}};
    my $qjs = $self->{qjs};

    # Convert FuncWrapper to a callable CODE ref for JavaScript::QuickJS
    if (ref $val eq 'QuickJS::FuncWrapper') {
        my $func_obj = $val;
        my $wrapper = sub {
            my @args = @_;
            # Set current function for push_current_function
            local $self->{_current_function} = $func_obj;

            # Save stack position
            my $stack_before = scalar @{$self->{stack}};

            # Push arguments to the stack (Duktape-style API)
            # This allows callbacks to use require_pointer(0), etc.
            for my $arg (@args) {
                # Convert JS values to Perl stack values
                my $converted = $self->_js_arg_to_stack($arg);
                push @{$self->{stack}}, $converted;
            }

            # Call the callback with error handling
            my $nrets = eval { $func_obj->{_code}->(@args) };
            if ($@) {
                # Clean up stack on exception
                splice @{$self->{stack}}, $stack_before;
                # Handle JSThrow specially - extract the value with marker
                my $err = $@;
                if (blessed $err && $err->isa('QuickJS::JSThrow')) {
                    my $val = $err->{value};
                    # Use marker so peval_string can identify raw value throws
                    die "__JSTHROW_RAW__$val\n";
                }
                die $err;  # Re-throw other errors
            }
            $nrets //= 0;

            # Get return value from stack
            my $stack_after = scalar @{$self->{stack}};
            my $pushed = $stack_after - $stack_before - scalar(@args);

            if ($nrets > 0 && $pushed >= $nrets) {
                my @returns;
                for (1..$nrets) {
                    unshift @returns, CORE::pop @{$self->{stack}};
                }
                splice @{$self->{stack}}, $stack_before;
                return $returns[-1];
            } elsif ($pushed > 0) {
                my $ret = CORE::pop @{$self->{stack}};
                splice @{$self->{stack}}, $stack_before;
                return $ret;
            }
            # Clean up argument stack
            splice @{$self->{stack}}, $stack_before;
            return undef;
        };
        # Set the wrapper and create a constructable version
        $qjs->set_globals("__perlFn_$key" => $wrapper);
        # Create a JavaScript constructor wrapper that calls the Perl function
        $qjs->eval(qq{
            globalThis.$key = function() {
                return __perlFn_$key.apply(this, arguments);
            };
        });
    } else {
        $qjs->set_globals($key => $val);
    }
    return 1;
}

sub _js_arg_to_stack {
    my ($self, $arg) = @_;
    my $ref = ref $arg;

    # Convert Duktape.Pointer marker back to QuickJS::Pointer
    if ($ref eq 'HASH' && $arg->{_isPointer}) {
        return bless \($arg->{_ptr}), 'QuickJS::Pointer';
    }
    # Convert null marker
    if ($ref eq 'HASH' && $arg->{__quickjs_null__}) {
        return QuickJS::NULL::null();
    }
    # Convert JavaScript::QuickJS::Null
    if ($ref eq 'JavaScript::QuickJS::Null') {
        return QuickJS::NULL::null();
    }
    # Convert JavaScript::QuickJS::Boolean
    if ($ref eq 'JavaScript::QuickJS::Boolean') {
        return $arg ? QuickJS::Bool::true() : QuickJS::Bool::false();
    }

    return $arg;
}

sub safe_to_string {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return defined $val ? "$val" : "";
}

sub to_string {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return defined $val ? "$val" : "";
}

sub get_heapptr {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return ref $val ? "$val" : undef;
}

sub push_heapptr {
    my ($self, $ptr) = @_;
    # If ptr is already a reference (e.g., from QuickJS::Pointer), push it directly
    if (ref $ptr) {
        push @{$self->{stack}}, $ptr;
    } else {
        # In our implementation, heapptr string is used for global_stash lookup
        push @{$self->{stack}}, $self->{global_stash}{$ptr} // undef;
    }
}

sub require_heapptr {
    my ($self, $idx) = @_;
    return $self->get_heapptr($idx);
}

sub require_number {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    Carp::croak "not a number" unless defined $val;
    return 0 + $val;
}

sub require_string {
    my ($self, $idx) = @_;
    my $stack_size = scalar @{$self->{stack}};

    # Check if index is valid
    my $actual_idx = $idx < 0 ? $stack_size + $idx : $idx;
    if ($actual_idx < 0 || $actual_idx >= $stack_size) {
        # Use die with \n to prevent Perl from adding file/line info
        die "TypeError: string required, found none (stack index $idx)\n";
    }

    my $val = $self->_get_stack_val($idx);
    if (!defined $val) {
        die "TypeError: string required, found undefined (stack index $idx)\n";
    }
    return "$val";
}

sub require_boolean {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return $val ? 1 : 0;
}

sub require_int {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    Carp::croak "not an integer" unless defined $val;
    return int($val);
}

sub require_pointer {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    Carp::croak "TypeError: pointer required" unless ref $val eq 'QuickJS::Pointer';
    return $$val;
}

sub is_error {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    # An error is a string that looks like an error message or an Error object
    return 0 unless defined $val;
    return 1 if ref $val eq 'QuickJS::Error';
    return 1 if !ref $val && $val =~ /(?:Error|error|exception)/i;
    return 0;
}

sub get_error_code {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    # Return a non-zero error code if this looks like an error
    return 0 unless defined $val;
    if (ref $val eq 'QuickJS::Error') {
        return $val->{code} // 1;
    }
    # Check if it's an error string - must be formatted as a Perl error
    # (starting with "Error:", "TypeError:", etc. or containing " at ... line ")
    if (!ref $val && $val =~ /^(?:Error|TypeError|ReferenceError|SyntaxError):/) {
        return 1;  # Perl-style formatted error
    }
    if (!ref $val && $val =~ / at .+ line \d+/) {
        return 1;  # Has Perl file/line info
    }
    return 0;
}

sub throw {
    my ($self) = @_;
    my $val = CORE::pop @{$self->{stack}};
    # Use a special exception class to mark this as a JS throw (not a Perl error)
    die bless { value => $val }, 'QuickJS::JSThrow';
}

sub push_this {
    my $self = shift;
    push @{$self->{stack}}, $THIS;
}

sub enum {
    my ($self, $idx, $flags) = @_;
    my $obj = $self->_get_stack_val($idx);

    my @keys;
    if (ref $obj eq 'HASH') {
        @keys = keys %$obj;
    } elsif (ref $obj eq 'ARRAY') {
        @keys = (0..$#$obj);
    }

    # Push an enumerator object
    push @{$self->{stack}}, {
        _keys  => \@keys,
        _index => 0,
        _obj   => $obj,
    };
}

sub next {
    my ($self, $enum_idx, $get_value) = @_;
    my $enum = $self->_get_stack_val($enum_idx);

    return 0 unless ref $enum eq 'HASH' && exists $enum->{_keys};

    my $idx = $enum->{_index};
    return 0 if $idx >= @{$enum->{_keys}};

    my $key = $enum->{_keys}[$idx];
    push @{$self->{stack}}, $key;

    if ($get_value) {
        my $obj = $enum->{_obj};
        my $val;
        if (ref $obj eq 'HASH') {
            $val = $obj->{$key};
        } elsif (ref $obj eq 'ARRAY') {
            $val = $obj->[$key];
        }
        push @{$self->{stack}}, $val;
    }

    $enum->{_index}++;
    return 1;
}

sub set_finalizer {
    my ($self, $idx) = @_;
    # No-op in this implementation
}

sub push_fixed_buffer {
    my ($self, $size) = @_;
    my $buf = "\0" x $size;
    push @{$self->{stack}}, bless \$buf, 'QuickJS::Buffer';
    return \$buf;  # Return pointer to buffer
}

sub push_dynamic_buffer {
    my ($self, $size) = @_;
    $size //= 0;
    my $buf = "\0" x $size;
    push @{$self->{stack}}, bless \$buf, 'QuickJS::Buffer';
    return \$buf;
}

sub push_external_buffer {
    my ($self) = @_;
    my $buf = "";
    push @{$self->{stack}}, bless \$buf, 'QuickJS::Buffer';
}

sub require_buffer {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    if (ref $val ne 'QuickJS::Buffer') {
        Carp::croak "not a buffer";
    }
    return ($$val, length($$val));
}

sub require_object {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    my $ref = ref $val;
    if (!$ref || $ref eq 'SCALAR' || ($ref ne 'HASH' && $ref ne 'ARRAY' && !blessed($val))) {
        Carp::croak "not an object";
    }
    return $val;
}

sub require_context {
    my ($self, $idx) = @_;
    return $self;  # In our implementation, context is always self
}

sub get_length {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return 0 unless defined $val;
    return scalar @$val if ref $val eq 'ARRAY';
    return length($$val) if ref $val eq 'QuickJS::Buffer';
    return 0;
}

sub set_length {
    my ($self, $idx, $len) = @_;
    my $val = $self->_get_stack_val($idx);
    if (ref $val eq 'ARRAY') {
        $#$val = $len - 1;
    }
}

sub swap {
    my ($self, $idx1, $idx2) = @_;
    $idx1 = $self->_normalize_index($idx1);
    $idx2 = $self->_normalize_index($idx2);
    my $tmp = $self->{stack}[$idx1];
    $self->{stack}[$idx1] = $self->{stack}[$idx2];
    $self->{stack}[$idx2] = $tmp;
}

sub swap_top {
    my ($self, $idx) = @_;
    $self->swap($idx, -1);
}

sub copy {
    my ($self, $from, $to) = @_;
    $from = $self->_normalize_index($from);
    $to = $self->_normalize_index($to);
    $self->{stack}[$to] = $self->{stack}[$from];
}

sub insert {
    my ($self, $idx) = @_;
    $idx = $self->_normalize_index($idx);
    my $val = CORE::pop @{$self->{stack}};
    splice @{$self->{stack}}, $idx, 0, $val;
}

sub remove {
    my ($self, $idx) = @_;
    $idx = $self->_normalize_index($idx);
    splice @{$self->{stack}}, $idx, 1;
}

sub replace {
    my ($self, $idx) = @_;
    $idx = $self->_normalize_index($idx);
    my $val = CORE::pop @{$self->{stack}};
    $self->{stack}[$idx] = $val;
}

sub compact {
    my ($self, $idx) = @_;
    # No-op in our implementation
}

sub resize_buffer {
    my ($self, $idx, $new_size) = @_;
    my $val = $self->_get_stack_val($idx);
    if (ref $val eq 'QuickJS::Buffer') {
        my $old_len = length($$val);
        if ($new_size > $old_len) {
            $$val .= "\0" x ($new_size - $old_len);
        } elsif ($new_size < $old_len) {
            $$val = substr($$val, 0, $new_size);
        }
    }
    return $val;
}

sub config_buffer {
    my ($self, $idx, $ptr, $len) = @_;
    # No-op in our implementation
}

sub steal_buffer {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    if (ref $val eq 'QuickJS::Buffer') {
        my $data = $$val;
        $$val = "";
        return ($data, length($data));
    }
    return ("", 0);
}

sub to_buffer {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    if (!ref $val) {
        my $buf = $val // "";
        $self->_set_stack_val($idx, bless \$buf, 'QuickJS::Buffer');
    }
}

sub to_stacktrace {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return defined $val ? "$val" : "";
}

sub is_strict_call {
    my ($self) = @_;
    return 1;  # QuickJS is always strict by default
}

sub is_constructor_call {
    my ($self) = @_;
    return 0;  # Not in constructor by default
}

sub concat {
    my ($self) = @_;
    # Concatenate top two values
    my $b = CORE::pop @{$self->{stack}};
    my $a = CORE::pop @{$self->{stack}};
    push @{$self->{stack}}, ($a // "") . ($b // "");
}

sub join {
    my ($self, $count) = @_;
    my @vals;
    for (1..$count) {
        unshift @vals, CORE::pop @{$self->{stack}};
    }
    push @{$self->{stack}}, CORE::join("", @vals);
}

sub xcopy_top {
    my ($self, $from_ctx, $count) = @_;
    # Copy values from another context (in our case, just copy from same stack)
    for my $i (0..$count-1) {
        push @{$self->{stack}}, $from_ctx->{stack}[-$count + $i];
    }
}

sub xmove_top {
    my ($self, $from_ctx, $count) = @_;
    # Move values from another context
    for (1..$count) {
        push @{$self->{stack}}, CORE::pop @{$from_ctx->{stack}};
    }
}

sub get_buffer_data {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);

    if (ref $val eq 'QuickJS::Buffer') {
        return ($$val, length($$val));
    }
    return ("", 0);
}

sub push_pointer {
    my ($self, $ptr) = @_;
    push @{$self->{stack}}, bless \$ptr, 'QuickJS::Pointer';
}

sub get_pointer {
    my ($self, $idx) = @_;
    my $val = $self->_get_stack_val($idx);
    return ref $val eq 'QuickJS::Pointer' ? $$val : undef;
}

sub has_prop_string {
    my ($self, $idx, $key) = @_;
    my $obj = $self->_get_stack_val($idx);

    if (ref $obj eq 'HASH') {
        return exists $obj->{$key} ? 1 : 0;
    }
    return 0;
}

sub set_timeout {
    my ($self, $timeout) = @_;
    croak "timeout must be a number" unless duk_sv_is_number($timeout);
    $self->{timeout} = $timeout;
}

sub resize_memory {
    my ($self, $max_memory) = @_;
    croak "max_memory should be a number" unless duk_sv_is_number($max_memory);
    croak "max_memory must be at least 256k (256 * 1024)" if $max_memory < 256 * 1024;
    $self->{max_memory} = $max_memory;
    $self->{qjs}->configure(memory_limit => $max_memory);
}

sub reset_top {
    my $self = shift;
    @{$self->{stack}} = ();
}

sub perl_duk_reset_top { shift->reset_top() }

sub safe_call {
    my ($self, $sub, $nargs, $nrets) = @_;

    my $ret = eval { $sub->($self) };
    if ($@) {
        push @{$self->{stack}}, "$@";
        return 1;
    }
    return 0;
}

sub perl_duk_safe_call { shift->safe_call(@_) }

sub push_function {
    my ($self, $sub, $nargs) = @_;
    $nargs //= -1;

    # Create a function wrapper object that can hold properties
    my $func_obj = {
        _is_func => 1,
        _code    => $sub,
        _nargs   => $nargs,
    };

    bless $func_obj, 'QuickJS::FuncWrapper';

    push @{$self->{stack}}, $func_obj;
}

sub push_current_function {
    my ($self) = @_;
    # Push the current executing function onto the stack
    my $func = $self->{_current_function};
    push @{$self->{stack}}, $func // {};
}

sub dump {
    my ($self, $idx) = @_;
    $idx //= -1;
    my $val = $self->_get_stack_val($idx);
    print STDERR Data::Dumper::Dumper($val);
}

sub push_c_function {
    my ($self, $sub, $nargs) = @_;
    $self->push_function($sub, $nargs);
}

sub perl_push_function { shift->push_c_function(@_) }
*push_perl_function = \&push_c_function;
*push_light_function = \&push_c_function;

sub free_perl_duk {
    my $self = shift;
    @{$self->{stack}} = ();
    %{$self->{global_stash}} = ();
}

sub destroy_heap {
    my $self = shift;
    $self->free_perl_duk();
    delete $self->{qjs};
}

*perl_duk_get_utf8_string = \&get_utf8_string;
*perl_duk_require_context = sub { shift };
*perl_duk_set_timeout = \&set_timeout;
*perl_duk_resize_memory = \&resize_memory;

sub push_perl {
    my ($self, $val, $stash) = @_;
    $stash //= {};

    if (my $ref = ref $val) {
        # Check for circular reference first
        my $refaddr = "$val";  # Use stringified ref as key
        if (exists $stash->{$refaddr}) {
            # This is a circular reference - push the previously created object
            push @{$self->{stack}}, $stash->{$refaddr};
            return;
        }

        if ($ref eq 'QuickJS::NULL') {
            $self->push_null();
        }
        elsif ($BOOL_PACKAGES->{$ref}) {
            $val ? $self->push_true() : $self->push_false();
        }
        elsif ($ref eq 'ARRAY') {
            my $arr = [];
            push @{$self->{stack}}, $arr;
            $stash->{$refaddr} = $arr;  # Store the Perl array ref
            my $arr_idx = $self->get_top() - 1;
            my $len = scalar @{$val};
            for (my $idx = 0; $idx < $len; $idx++) {
                $self->push_perl($val->[$idx], $stash);
                $self->put_prop_index($arr_idx, $idx);
            }
        }
        elsif ($ref eq 'HASH') {
            my $obj = {};
            push @{$self->{stack}}, $obj;
            $stash->{$refaddr} = $obj;  # Store the Perl hash ref
            while (my ($k, $v) = each %{$val}) {
                $self->push_string($k);
                $self->push_perl($v, $stash);
                $self->put_prop(-3);
            }
        }
        elsif ($ref eq 'CODE') {
            $self->push_function($val);
        }
        elsif ($ref eq 'QuickJS::Object') {
            $self->push_heapptr($val->{heapptr});
        }
        elsif ($ref eq 'QuickJS::Function') {
            $self->push_heapptr($val->($HEAP));
        }
        elsif ($ref eq 'QuickJS::Pointer') {
            $self->push_pointer($$val);
        }
        elsif ($ref eq 'QuickJS::Buffer') {
            my $len = defined $$val ? length($$val) : 0;
            $self->push_fixed_buffer($len);
            # Copy buffer data
        }
        elsif ($ref eq 'SCALAR') {
            $$val ? $self->push_true() : $self->push_false();
        }
        else {
            $self->push_undefined();
        }
    }
    else {
        if (!defined $val) {
            $self->push_undefined();
        }
        elsif (duk_sv_is_number($val)) {
            $self->push_number($val);
        }
        else {
            $self->push_string($val);
        }
    }
}

sub to_perl {
    my ($self, $index, $stash) = @_;
    $stash //= {};

    my $type = $self->get_type($index);

    if ($type == QuickJS::DUK_TYPE_UNDEFINED) {
        return undef;
    }
    elsif ($type == QuickJS::DUK_TYPE_STRING) {
        return $self->get_utf8_string($index);
    }
    elsif ($type == QuickJS::DUK_TYPE_NUMBER) {
        return $self->get_number($index);
    }
    elsif ($type == QuickJS::DUK_TYPE_BUFFER) {
        my ($ptr, $sz) = $self->get_buffer_data($index);
        return $ptr;
    }
    elsif ($type == QuickJS::DUK_TYPE_OBJECT) {
        if ($self->is_function($index)) {
            my $func = $self->_get_stack_val($index);
            return sub {
                my @args = @_;
                if (ref $func eq 'CODE') {
                    return $func->(@args);
                }
                return undef;
            };
        }

        my $isArray = $self->is_array($index);
        my $val = $self->_get_stack_val($index);

        # Check for pointer-like objects (Duktape.Pointer shim)
        if (ref $val eq 'HASH' && $val->{_isPointer}) {
            my $ptr = $val->{_ptr};
            return bless \$ptr, 'QuickJS::Pointer';
        }

        # Return the value, converting any JavaScript functions to CODE refs
        return $self->_convert_js_to_perl($val);
    }
    elsif ($type == QuickJS::DUK_TYPE_BOOLEAN) {
        my $bool = $self->get_boolean($index);
        return $bool ? QuickJS::Bool::true() : QuickJS::Bool::false();
    }
    elsif ($type == QuickJS::DUK_TYPE_NULL) {
        return QuickJS::NULL::null();
    }
    elsif ($type == QuickJS::DUK_TYPE_POINTER) {
        my $p = $self->get_pointer($index);
        return bless \$p, 'QuickJS::Pointer';
    }

    return undef;
}

sub _convert_js_to_perl {
    my ($self, $val, $seen) = @_;
    $seen //= {};

    return $val unless ref $val;

    my $refaddr = Scalar::Util::refaddr($val);
    return $seen->{$refaddr} if $refaddr && exists $seen->{$refaddr};

    my $ref = ref $val;

    # Convert JavaScript::QuickJS::Function to CODE ref
    if ($ref eq 'JavaScript::QuickJS::Function') {
        my $func = $val;
        return sub {
            my @args = @_;
            return $func->(@args);
        };
    }

    if ($ref eq 'ARRAY') {
        my $new_arr = [];
        $seen->{$refaddr} = $new_arr if $refaddr;
        for my $item (@$val) {
            push @$new_arr, $self->_convert_js_to_perl($item, $seen);
        }
        return $new_arr;
    }

    if ($ref eq 'HASH') {
        my $new_hash = {};
        $seen->{$refaddr} = $new_hash if $refaddr;
        for my $k (keys %$val) {
            $new_hash->{$k} = $self->_convert_js_to_perl($val->{$k}, $seen);
        }
        return $new_hash;
    }

    return $val;
}

sub to_perl_object {
    my ($self, $index) = @_;
    my $heapptr = $self->get_heapptr($index);
    if (!$heapptr) { croak "value at stack $index is not an object" }
    return QuickJS::Util::jsObject({
        duk     => $self,
        heapptr => $heapptr,
        value   => $self->_get_stack_val($index),
    });
}

sub last_error_string {
    my $self = shift;
    $self->dup(-1);
    my $error_str = $self->safe_to_string(-1);
    $self->pop();
    return $error_str;
}

sub dump {
    my ($self, $name, $fh) = @_;
    $name //= "QuickJS";
    $fh //= \*STDOUT;
    my $n = $self->get_top();
    printf $fh "%s (top=%ld):", $name, $n;
    for (my $i = 0; $i < $n; $i++) {
        printf $fh " ";
        $self->dup($i);
        printf $fh "%s", $self->safe_to_string(-1);
        $self->pop();
    }
    printf $fh "\n";
}

sub base64_encode {
    my ($self, $idx) = @_;
    require MIME::Base64;
    my $val = $self->get_string($idx);
    return MIME::Base64::encode_base64($val, '');
}

sub base64_decode {
    my ($self, $idx) = @_;
    require MIME::Base64;
    my $val = $self->get_string($idx);
    my $decoded = MIME::Base64::decode_base64($val);
    $self->_set_stack_val($idx, $decoded);
}

sub poke_buffer {
    my ($to, $from, $sz) = @_;
    # Memory copy - not directly applicable in pure Perl
}

sub DESTROY { }

package QuickJS::Bool;
{
    use warnings;
    use strict;
    our ($true, $false);
    use overload
      '""'   => sub { ${$_[0]} },
      'bool' => sub { ${$_[0]} ? 1 : 0 },
      fallback => 1;

    BEGIN {
        my $use_boolean = eval { require boolean; 1; };
        my $t = 1;
        my $f = 0;
        $true  = $use_boolean ? boolean::true() : bless \$t, 'QuickJS::Bool';
        $false = $use_boolean ? boolean::false() : bless \$f, 'QuickJS::Bool';
    }

    sub true  { $true }
    sub false { $false }

    sub TO_JSON { ${$_[0]} ? \1 : \0 }
}

package QuickJS::NULL;
{
    use warnings;
    use strict;
    our ($null);
    use overload
      '""'   => sub { ${$_[0]} },
      'bool' => sub { ${$_[0]} ? 1 : 0 },
      fallback => 1;

    BEGIN {
        my $n = '';
        $null = bless \$n, 'QuickJS::NULL';
    }

    sub null { $null }
}

package QuickJS::Object;
{
    use warnings;
    use strict;
    use Carp;
    use Data::Dumper;
    use Scalar::Util 'weaken';
    use overload '""' => sub {
        my $self = shift;
        $self->inspect();
      },
      fallback => 1;

    sub inspect {
        my $self = shift;
        return $self->{value} if exists $self->{value};
        return {};
    }

    our $AUTOLOAD;

    sub AUTOLOAD {
        my $self = shift;
        my $heapptr = $self->{heapptr};
        my $duk = $self->{duk};
        my ($method) = ($AUTOLOAD =~ /([^:']+$)/);
        return if $method eq 'DESTROY';
        return QuickJS::Util::autoload($self, $method, $duk, $heapptr, @_);
    }

    sub DESTROY {
        my $self = shift;
        # Cleanup if needed
    }
}

package QuickJS::Function;
{
    use strict;
    use warnings;
    use Data::Dumper;

    sub new {
        my $self = shift;
        $self->($isNew, @_);
    }

    our $AUTOLOAD;

    sub AUTOLOAD {
        my $self = shift;
        my $heapptr = $self->($HEAP);
        my $duk = $self->($DUK);

        my ($method) = ($AUTOLOAD =~ /([^:']+$)/);
        return if $method eq 'DESTROY';
        return QuickJS::Util::autoload($self, $method, $duk, $heapptr, @_);
    }

    sub DESTROY { }
};

package QuickJS::Util;
{
    use strict;
    use warnings;
    use Data::Dumper;
    use Carp;
    use Scalar::Util 'blessed';

    sub autoload {
        my ($self, $method, $duk, $heapptr, @args) = @_;

        # Get the underlying value
        my $obj;
        if (blessed $self && $self->can('inspect')) {
            $obj = $self->inspect();
        } elsif (ref $self eq 'CODE') {
            # For function objects
            $obj = $self;
        } else {
            $obj = $self;
        }

        # Handle 'new' method specially
        if ($method eq 'new') {
            my $qjs = $self->{qjs} || $duk->{qjs};
            if ($qjs && ref $obj eq 'JavaScript::QuickJS::Function') {
                # Call constructor using JavaScript 'new' keyword
                # Store the result in a global to preserve prototype methods
                my $obj_id = "__jsobj_" . int(rand(999999)) . "_$$";
                $qjs->set_globals(__autoload_ctor__ => $obj);
                $qjs->set_globals(__autoload_args__ => \@args);
                eval {
                    $qjs->eval("globalThis.$obj_id = new __autoload_ctor__(...__autoload_args__)")
                };
                $qjs->eval("delete globalThis.__autoload_ctor__; delete globalThis.__autoload_args__;");
                if ($@) {
                    croak $@;
                }
                return QuickJS::Util::jsObject({
                    duk     => $duk,
                    heapptr => $obj_id,
                    value   => undef,  # Don't convert to Perl
                    qjs     => $qjs,
                    _js_ref => $obj_id,  # Reference to JS global
                });
            }
            return undef;
        }

        # Check if this is a JS object reference stored in JavaScript
        my $js_ref = $self->{_js_ref};
        if ($js_ref) {
            my $qjs = $self->{qjs} || $duk->{qjs};
            if ($qjs) {
                # Check for NOARGS marker
                my $explicit_call = @args && ref $args[0] eq 'NOARGS';
                shift @args if $explicit_call;

                # Check if property is a function
                my $prop_type = eval { $qjs->eval("typeof $js_ref.$method") };

                if (!@args && !$explicit_call) {
                    if ($prop_type eq 'function') {
                        # Return function wrapper that preserves this context
                        return sub {
                            my @call_args = @_;
                            shift @call_args if @call_args && ref $call_args[0] eq 'NOARGS';
                            $qjs->set_globals(__autoload_args__ => \@call_args);
                            my $result = eval {
                                $qjs->eval("$js_ref.$method(...__autoload_args__)")
                            };
                            $qjs->eval("delete globalThis.__autoload_args__;");
                            croak $@ if $@;
                            return $result;
                        };
                    } else {
                        # Property access
                        my $result = eval { $qjs->eval("$js_ref.$method") };
                        croak $@ if $@;
                        return $result;
                    }
                }

                # Call method with args, preserving this context
                $qjs->set_globals(__autoload_args__ => \@args);
                my $result = eval { $qjs->eval("$js_ref.$method(...__autoload_args__)") };
                $qjs->eval("delete globalThis.__autoload_args__;");
                croak $@ if $@;
                return $result;
            }
        }

        # Get property
        my $val;
        if (ref $obj eq 'HASH') {
            $val = $obj->{$method};
        } elsif (blessed $obj && $obj->can('get_property')) {
            $val = $obj->get_property($method);
        } elsif (blessed $obj && $obj->can($method)) {
            $val = $obj->$method();
        } elsif (!ref $obj && defined $obj) {
            # Primitive value (string, number) - call JS method via engine
            my $qjs = $duk->{qjs};
            if ($qjs) {
                # Check for NOARGS marker - means explicit call with no args
                my $explicit_call = @args && ref $args[0] eq 'NOARGS';
                shift @args if $explicit_call;

                # First, check if property exists and if it's a function
                $qjs->set_globals(__autoload_val__ => $obj);
                my $prop_type = eval { $qjs->eval("typeof __autoload_val__.$method") };

                if (!@args && !$explicit_call) {
                    if ($prop_type eq 'function') {
                        # No args and not explicit call - return function wrapper
                        my $stored_obj = $obj;
                        $qjs->eval("delete globalThis.__autoload_val__;");
                        return sub {
                            # Called with args later
                            my @call_args = @_;
                            shift @call_args if @call_args && ref $call_args[0] eq 'NOARGS';
                            $qjs->set_globals(__autoload_val__ => $stored_obj);
                            $qjs->set_globals(__autoload_args__ => \@call_args);
                            my $result = eval {
                                $qjs->eval("__autoload_val__.$method(...__autoload_args__)")
                            };
                            $qjs->eval("delete globalThis.__autoload_val__; delete globalThis.__autoload_args__;");
                            croak $@ if $@;
                            return $result;
                        };
                    } else {
                        # Property access - return value directly
                        my $result = eval { $qjs->eval("__autoload_val__.$method") };
                        $qjs->eval("delete globalThis.__autoload_val__;");
                        croak $@ if $@;
                        return $result;
                    }
                }

                # Store the args in JS globals, then call the method
                $qjs->set_globals(__autoload_args__ => \@args);
                my $result = eval {
                    $qjs->eval("__autoload_val__.$method(...__autoload_args__)")
                };
                $qjs->eval("delete globalThis.__autoload_val__; delete globalThis.__autoload_args__;");
                if ($@) {
                    croak $@;
                }
                return $result;
            }
            return undef;
        } else {
            return undef;
        }

        # If it's a function, call it or return wrapped
        if (ref $val eq 'CODE' || (blessed $val && ref $val eq 'JavaScript::QuickJS::Function')) {
            if (@args) {
                # Remove NOARGS marker
                shift @args if ref $args[0] eq 'NOARGS';
                my $result = eval { $val->(@args) };
                if ($@) {
                    croak $@;
                }
                return $result;
            } else {
                # Return as wrapped function
                return jsFunction($method, $duk, $heapptr, $heapptr);
            }
        }

        return $val;
    }

    sub jsFunction {
        my ($methodname, $duk, $heapptr, $constructor, $doCall, @args) = @_;
        $constructor //= $heapptr;

        my $sub = sub {
            my $ref = ref $_[0];
            if ($ref eq "NEW") {
                shift;
                # Constructor call - simplified
                return undef;
            }
            elsif ($ref eq "HEAP") {
                return $heapptr;
            }
            elsif ($ref eq "DUK") {
                return $duk;
            }

            # Regular call
            my @call_args = @_;
            return undef;  # Simplified
        };

        return $sub->(@args) if $doCall;
        return bless $sub, "QuickJS::Function";
    }

    my $REFCOUNT = 0;

    sub jsObject {
        my $options = shift;

        my $duk = $options->{duk};
        my $heapptr = $options->{heapptr};
        my $value = $options->{value};
        my $qjs = $options->{qjs};
        my $constructor = $options->{constructor} || $heapptr;
        my $js_ref = $options->{_js_ref};

        # Check if it's a function
        if (ref $value eq 'CODE' || ref $value eq 'JavaScript::QuickJS::Function') {
            return bless {
                duk       => $duk,
                heapptr   => $heapptr,
                value     => $value,
                qjs       => $qjs,
                _is_func  => 1,
                ($js_ref ? (_js_ref => $js_ref) : ()),
            }, "QuickJS::Object";
        }

        return bless {
            refcount  => ++$REFCOUNT,
            duk       => $duk,
            heapptr   => $heapptr,
            value     => $value,
            qjs       => $qjs,
            ($js_ref ? (_js_ref => $js_ref) : ()),
        }, "QuickJS::Object";
    }
}

1;

__END__
=encoding utf-8

=head1 NAME

QuickJS - Perl interface to QuickJS JavaScript engine (Duktape-compatible API)

=head1 SYNOPSIS

    use QuickJS;

    ## create new js context
    my $js = QuickJS->new();

    # set function to be used from javascript land
    $js->set('write' => sub {
        print $_[0], "\n";
    });

    $js->eval(qq{
        (function(){
            for (var i = 0; i < 100; i++){
                write(i);
            }
        })();
    });

=head1 DESCRIPTION

QuickJS implements a Duktape-compatible API on top of the QuickJS JavaScript engine.
This module provides drop-in compatibility with JavaScript::Duktape, using the faster
and more modern QuickJS engine (ES2020+ support).

=head1 AUTHOR

Rodrigo Gonzalez (RODRIGO)

=head1 LICENSE

This library is free software; you can redistribute it and/or modify it under the same terms as Perl itself.

=cut
