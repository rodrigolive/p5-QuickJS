
use lib qw(lib blib/lib blib/arch);
use strict;
use warnings;
use QuickJS;
use Data::Dumper;
use Test::More;

my $js  = QuickJS->new( max_memory => 256 * 1024 );

my $duk = $js->duk;

eval {
    $duk->eval_string(q{
        var str = '';
        while(1){
            str += 'XXXXXXXXXXXXXXXXXXXXXXXXXXX';
        }
    });
};

ok $@ =~ /memory/;

done_testing();
