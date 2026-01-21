
use lib qw(lib blib/lib blib/arch);
use strict;
use warnings;
use QuickJS;
use Test::More;

{
    local $@;
    eval {
        my $js = QuickJS->new( max_memory => 1 );
    };

    ok $@ =~ /must be at least/;
}

{
    local $@;
    eval {
        my $js = QuickJS->new( timeout => '1' );
    };

    ok $@ =~ /must be a number/;
}

{
    local $@;
    eval {
        my $js = QuickJS->new( max_memory => 256 * 1024 );
        $js->resize_memory(1);
    };

    ok $@ =~ /must be at least/;
}

{
    local $@;
    eval {
        my $js = QuickJS->new( max_memory => 'xxxxx' );
    };

    ok $@ =~ /must be a number/;
}

{
    local $@;
    eval {
        my $js = QuickJS->new();
        $js->set_timeout();
    };

    ok $@ =~ /must be a number/;
}

done_testing();
