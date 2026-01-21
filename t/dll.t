use lib qw(lib blib/lib blib/arch);
use strict;
use warnings;
use Test::More;

# Skip this test - it's for Duktape's native DLL loading which QuickJS doesn't need
plan skip_all => 'Native DLL loading not supported in QuickJS backend';
